import 'dart:convert';

import '../model/project.dart';
import 'project_codec.dart';
import 'zip.dart';

/// A file a bundle can include: its size (if known) and a fresh stream of
/// its bytes.
class BundleSource {
  const BundleSource({required this.length, required this.open});

  final int? length;
  final Stream<List<int>> Function() open;
}

/// What a bundle holds, written as `manifest.json`.
class BundleManifest {
  const BundleManifest({
    required this.kind,
    required this.name,
    required this.createdAtMs,
    this.files = const {},
    this.missing = const [],
  });

  /// `project` or `template`.
  final String kind;
  final String name;
  final int createdAtMs;

  /// Bundled entry → original URI.
  final Map<String, String> files;

  /// URIs that could not be read when the bundle was made.
  final List<String> missing;

  bool get isTemplate => kind == ProjectBundle.templateKind;

  Map<String, Object?> toJson() => {
    'format': ProjectBundle.format,
    'version': ProjectBundle.version,
    'kind': kind,
    'name': name,
    'createdAtMs': createdAtMs,
    'files': files,
    if (missing.isNotEmpty) 'missing': missing,
  };

  factory BundleManifest.fromJson(Map<String, dynamic> json) {
    if (json['format'] != ProjectBundle.format) {
      throw const ProjectFormatException('Not a Just Video Editor bundle');
    }
    final version = (json['version'] as num?)?.toInt() ?? 0;
    if (version > ProjectBundle.version) {
      throw ProjectFormatException(
        'Bundle was made by a newer version of the app (format $version)',
      );
    }
    return BundleManifest(
      kind: json['kind'] as String? ?? ProjectBundle.projectKind,
      name: json['name'] as String? ?? 'Imported project',
      createdAtMs: (json['createdAtMs'] as num?)?.toInt() ?? 0,
      files: {
        for (final e in ((json['files'] as Map?) ?? const {}).entries)
          e.key as String: e.value as String,
      },
      missing: [
        for (final m in (json['missing'] as List?) ?? const []) m as String,
      ],
    );
  }
}

/// `.jvp` project bundles: one ZIP with the project, its media and the
/// resources effects need (imported LUTs, mattes), to move a project between
/// devices or share it as a template.
///
/// Inside the bundle every bundled URI is replaced by `bundle:<entry>`;
/// [BundleContents.unpack] stores the files and points the project at them.
abstract final class ProjectBundle {
  static const format = 'just_video_editor.bundle';
  static const version = 1;
  static const fileExtension = 'jvp';
  static const projectKind = 'project';
  static const templateKind = 'template';
  static const manifestEntry = 'manifest.json';
  static const projectEntry = 'project.json';
  static const scheme = 'bundle:';

  /// Every file [project] depends on, URI → a file name for it. Resources
  /// shipped with the app (`asset:`) and generated graphics are left out.
  static Map<String, String> dependencies(Project project) {
    final out = <String, String>{};
    for (final a in project.assets.values) {
      out.putIfAbsent(a.uri, () => _fileName(a.name, a.uri, a.mimeType));
    }
    for (final clip in project.allClips) {
      for (final e in clip.effects) {
        final r = e.resource;
        if (r == null || r.startsWith('asset:') || r.startsWith(scheme)) {
          continue;
        }
        out.putIfAbsent(r, () => _fileName(null, r, null));
      }
    }
    return out;
  }

  /// Writes [project] as a bundle to [out]. [source] opens each dependency
  /// (null when it cannot be read, which is recorded as missing). Returns the
  /// manifest written.
  static Future<BundleManifest> write(
    Project project,
    ZipOutput out, {
    required Future<BundleSource?> Function(String uri) source,
    bool template = false,
    int? nowMs,
    void Function(double progress)? onProgress,
  }) async {
    final deps = dependencies(project);
    final sources = <String, BundleSource>{};
    final missing = <String>[];
    for (final uri in deps.keys) {
      final s = await source(uri);
      if (s == null) {
        missing.add(uri);
      } else {
        sources[uri] = s;
      }
    }

    final entries = <String, String>{}; // uri → entry
    final used = <String>{};
    var index = 0;
    for (final uri in sources.keys) {
      final name = deps[uri]!;
      var entry = 'media/$name';
      while (!used.add(entry)) {
        entry = 'media/${++index}-$name';
      }
      entries[uri] = entry;
    }

    final manifest = BundleManifest(
      kind: template ? templateKind : projectKind,
      name: project.name,
      createdAtMs: nowMs ?? DateTime.now().millisecondsSinceEpoch,
      files: {for (final e in entries.entries) e.value: e.key},
      missing: missing,
    );
    final plain = jsonDecode(jsonEncode(ProjectCodec.encode(project)));
    final json = _mapStrings(plain, (s) {
      final entry = entries[s];
      return entry == null ? s : '$scheme$entry';
    });

    final zip = ZipWriter(out);
    await zip.addBytes(
      manifestEntry,
      utf8.encode(
        const JsonEncoder.withIndent('  ').convert(manifest.toJson()),
      ),
    );
    await zip.addBytes(projectEntry, utf8.encode(jsonEncode(json)));
    final total = sources.values.fold<int>(
      0,
      (sum, s) => sum + (s.length ?? 0),
    );
    var done = 0;
    for (final MapEntry(key: uri, value: s) in sources.entries) {
      await zip.addStream(
        entries[uri]!,
        s.open().map((chunk) {
          done += chunk.length;
          if (total > 0) onProgress?.call((done / total).clamp(0.0, 1.0));
          return chunk;
        }),
        sizeHint: s.length,
      );
    }
    await zip.close();
    onProgress?.call(1);
    return manifest;
  }

  /// Opens a bundle for inspection or unpacking.
  static Future<BundleContents> read(ZipInput input) async {
    final zip = await ZipReader.open(input);
    final manifestFile = zip[manifestEntry];
    final projectFile = zip[projectEntry];
    if (manifestFile == null || projectFile == null) {
      throw const ProjectFormatException('Not a Just Video Editor bundle');
    }
    final manifest = BundleManifest.fromJson(
      (jsonDecode(
        utf8.decode(await zip.readBytes(manifestFile, maxSize: 4 << 20)),
      ) as Map).cast<String, dynamic>(),
    );
    final envelope = (jsonDecode(
      utf8.decode(await zip.readBytes(projectFile, maxSize: 64 << 20)),
    ) as Map).cast<String, dynamic>();
    return BundleContents._(zip, manifest, envelope);
  }

  /// A file name for [uri] that keeps its real extension (engines probe
  /// stills by it): from the URI path, else the MIME type, else [name].
  static String _fileName(String? name, String uri, String? mime) {
    final last = Uri.tryParse(uri)?.pathSegments.lastOrNull ?? '';
    var base = (name ?? last).replaceAll(RegExp(r'[^A-Za-z0-9._ -]'), '_');
    if (base.isEmpty) base = 'file';
    final ext = _extensionOf(last).isNotEmpty
        ? _extensionOf(last)
        : (_extensionFor(mime).isNotEmpty
              ? _extensionFor(mime)
              : _extensionOf(base));
    if (ext.isNotEmpty && _extensionOf(base) != ext) base = '$base.$ext';
    return base.length > 80 ? base.substring(base.length - 80) : base;
  }

  static String _extensionOf(String name) {
    final dot = name.lastIndexOf('.');
    if (dot <= 0 || dot == name.length - 1) return '';
    final ext = name.substring(dot + 1).toLowerCase();
    return RegExp(r'^[a-z0-9]{1,5}$').hasMatch(ext) ? ext : '';
  }

  static String _extensionFor(String? mime) => switch (mime) {
    'video/mp4' => 'mp4',
    'video/quicktime' => 'mov',
    'video/webm' => 'webm',
    'image/jpeg' => 'jpg',
    'image/png' => 'png',
    'image/webp' => 'webp',
    'image/gif' => 'gif',
    'audio/mpeg' => 'mp3',
    'audio/mp4' || 'audio/aac' => 'm4a',
    'audio/wav' || 'audio/x-wav' => 'wav',
    'audio/ogg' => 'ogg',
    _ => '',
  };
}

/// An opened bundle.
class BundleContents {
  BundleContents._(this.zip, this.manifest, this.envelope);

  final ZipReader zip;
  final BundleManifest manifest;

  /// The project envelope with `bundle:` URIs.
  final Map<String, dynamic> envelope;

  /// Total size of the bundled files.
  int get mediaBytes =>
      [for (final entry in manifest.files.keys) zip[entry]?.size ?? 0]
          .fold(0, (a, b) => a + b);

  /// Stores every bundled file with [store] (which returns the URI to use
  /// for it) and returns the project as a new one with [projectId].
  Future<Project> unpack({
    required String projectId,
    required Future<String> Function(
      String entry,
      Stream<List<int>> data,
      int size,
    )
    store,
    String? name,
    int? nowMs,
    void Function(double progress)? onProgress,
  }) async {
    final uris = <String, String>{};
    final total = mediaBytes;
    var done = 0;
    for (final entry in manifest.files.keys) {
      final file = zip[entry];
      if (file == null) continue;
      final before = done;
      uris['${ProjectBundle.scheme}$entry'] = await store(
        entry,
        zip.openRead(file).map((chunk) {
          done += chunk.length;
          if (total > 0) onProgress?.call((done / total).clamp(0.0, 1.0));
          return chunk;
        }),
        file.size,
      );
      done = before + file.size;
    }
    final mapped = (_mapStrings(envelope, (s) => uris[s] ?? s) as Map)
        .cast<String, dynamic>();
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final project = (mapped['project'] as Map).cast<String, dynamic>();
    mapped['project'] = {
      ...project,
      'id': projectId,
      'name': name ?? project['name'] ?? manifest.name,
      'createdAtMs': now,
      'modifiedAtMs': now,
    };
    onProgress?.call(1);
    return ProjectCodec.decode(mapped);
  }
}

Object? _mapStrings(Object? json, String Function(String) f) => switch (json) {
  final String s => f(s),
  final Map m => {for (final e in m.entries) e.key: _mapStrings(e.value, f)},
  final List l => [for (final v in l) _mapStrings(v, f)],
  _ => json,
};
