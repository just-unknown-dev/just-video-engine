import '../model/project.dart';

class HistoryEntry {
  const HistoryEntry({
    required this.before,
    required this.after,
    required this.label,
    required this.atMs,
    this.coalesceKey,
  });

  final Project before;
  final Project after;
  final String label;
  final int atMs;
  final Object? coalesceKey;
}

/// Snapshot-based undo/redo.
///
/// Projects are immutable and share unchanged tracks and clips, so keeping
/// whole snapshots is cheap and makes undo exact.
class EditHistory {
  EditHistory({this.limit = 200, this.coalesceWindowMs = 1500});

  final int limit;

  /// Edits with the same coalesce key closer together than this merge into
  /// one undo step (slider drags, nudges).
  final int coalesceWindowMs;

  final List<HistoryEntry> _undo = [];
  final List<HistoryEntry> _redo = [];

  bool get canUndo => _undo.isNotEmpty;
  bool get canRedo => _redo.isNotEmpty;
  String? get undoLabel => _undo.isEmpty ? null : _undo.last.label;
  String? get redoLabel => _redo.isEmpty ? null : _redo.last.label;
  int get length => _undo.length;

  void record(
    Project before,
    Project after,
    String label, {
    Object? coalesceKey,
    int? nowMs,
  }) {
    if (identical(before, after)) return;
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    _redo.clear();
    if (coalesceKey != null && _undo.isNotEmpty) {
      final last = _undo.last;
      if (last.coalesceKey == coalesceKey &&
          identical(last.after, before) &&
          now - last.atMs <= coalesceWindowMs) {
        _undo[_undo.length - 1] = HistoryEntry(
          before: last.before,
          after: after,
          label: label,
          atMs: now,
          coalesceKey: coalesceKey,
        );
        return;
      }
    }
    _undo.add(
      HistoryEntry(
        before: before,
        after: after,
        label: label,
        atMs: now,
        coalesceKey: coalesceKey,
      ),
    );
    if (_undo.length > limit) _undo.removeAt(0);
  }

  /// Returns the project to show after undoing, or `null` if nothing to undo.
  Project? undo() {
    if (_undo.isEmpty) return null;
    final entry = _undo.removeLast();
    _redo.add(entry);
    return entry.before;
  }

  Project? redo() {
    if (_redo.isEmpty) return null;
    final entry = _redo.removeLast();
    _undo.add(entry);
    return entry.after;
  }

  /// Ends any coalescing run so the next edit starts a fresh undo step.
  void seal() {
    if (_undo.isEmpty || _undo.last.coalesceKey == null) return;
    final last = _undo.removeLast();
    _undo.add(
      HistoryEntry(
        before: last.before,
        after: last.after,
        label: last.label,
        atMs: last.atMs,
      ),
    );
  }

  void clear() {
    _undo.clear();
    _redo.clear();
  }
}
