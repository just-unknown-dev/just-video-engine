import 'dart:convert';

import '../model/project.dart';

typedef ProjectMigration = Map<String, dynamic> Function(
  Map<String, dynamic> json,
);

class ProjectFormatException implements Exception {
  const ProjectFormatException(this.message);

  final String message;

  @override
  String toString() => 'ProjectFormatException: $message';
}

/// Reads and writes project files.
///
/// Files are wrapped in an envelope with a format version. When the format
/// changes, bump [currentVersion] and add a migration from the previous
/// version to [migrations]; old files are upgraded on load.
abstract final class ProjectCodec {
  static const String format = 'just_video_editor.project';
  static const int currentVersion = 1;

  /// `migrations[n]` upgrades a version-`n` project map to version `n + 1`.
  static final Map<int, ProjectMigration> migrations = {};

  static Map<String, Object?> encode(Project project) => {
    'format': format,
    'version': currentVersion,
    'project': project.toJson(),
  };

  static String encodeString(Project project, {bool pretty = false}) => pretty
      ? const JsonEncoder.withIndent('  ').convert(encode(project))
      : jsonEncode(encode(project));

  static Project decode(Map<String, dynamic> envelope) {
    if (envelope['format'] != format) {
      throw const ProjectFormatException('Not a Just Video Editor project');
    }
    var version = (envelope['version'] as num?)?.toInt() ?? 0;
    if (version > currentVersion) {
      throw ProjectFormatException(
        'Project was saved by a newer version of the app (format $version)',
      );
    }
    var json = (envelope['project'] as Map).cast<String, dynamic>();
    while (version < currentVersion) {
      final migrate = migrations[version];
      if (migrate == null) {
        throw ProjectFormatException('No migration from format $version');
      }
      json = migrate(json);
      version++;
    }
    return Project.fromJson(json);
  }

  static Project decodeString(String source) =>
      decode((jsonDecode(source) as Map).cast<String, dynamic>());
}
