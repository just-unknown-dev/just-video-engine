import 'dart:math';

final Random _random = Random();
int _counter = 0;

/// Short, sortable, collision-resistant id such as `c_lx3k9a2f_7q1m`.
///
/// Ids only need to be unique within a project, so a millisecond timestamp
/// plus a counter and a little randomness is plenty.
String newId([String prefix = '']) {
  final time = DateTime.now().millisecondsSinceEpoch.toRadixString(36);
  _counter = (_counter + 1) % 1296;
  final tail =
      _counter.toRadixString(36).padLeft(2, '0') +
      _random.nextInt(1296).toRadixString(36).padLeft(2, '0');
  return prefix.isEmpty ? '${time}_$tail' : '${prefix}_${time}_$tail';
}
