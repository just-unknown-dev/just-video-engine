import 'dart:io';
import 'dart:typed_data';

import 'package:just_deflate/just_deflate.dart';

/// Reads matte files written by the Android engine's `MatteWriter`:
/// "JVMT" · version · frames (pts, width, height, length, zlib bytes)… ·
/// index (pts, offset)… · count · index offset · "TMVJ", big-endian.
class MatteFile {
  MatteFile._(this._file, this._times, this._offsets);

  static MatteFile open(String path) {
    final file = File(path).openSync();
    final length = file.lengthSync();
    file.setPositionSync(length - 16);
    final tail = ByteData.sublistView(file.readSync(16));
    final count = tail.getInt32(0);
    final indexOffset = tail.getInt64(4);
    if (String.fromCharCodes(tail.buffer.asUint8List(tail.offsetInBytes + 12, 4)) != 'TMVJ') {
      file.closeSync();
      throw const FormatException('Not a matte file');
    }
    file.setPositionSync(indexOffset);
    final index = ByteData.sublistView(file.readSync(count * 16));
    return MatteFile._(
      file,
      [for (var i = 0; i < count; i++) index.getInt64(i * 16)],
      [for (var i = 0; i < count; i++) index.getInt64(i * 16 + 8)],
    );
  }

  final RandomAccessFile _file;
  final List<int> _times;
  final List<int> _offsets;
  int _loaded = -1;
  (int, int, Uint8List)? _frame;

  /// The mask shown at [timeUs] (the last frame at or before it) as
  /// (width, height, 8-bit values, rows top first).
  (int, int, Uint8List)? maskAt(int timeUs) {
    if (_times.isEmpty) return null;
    var lo = 0;
    var hi = _times.length - 1;
    if (timeUs > _times[0]) {
      while (lo < hi) {
        final mid = (lo + hi + 1) >> 1;
        if (_times[mid] <= timeUs) {
          lo = mid;
        } else {
          hi = mid - 1;
        }
      }
    }
    if (lo == _loaded) return _frame;
    _file.setPositionSync(_offsets[lo]);
    final head = ByteData.sublistView(_file.readSync(20));
    final width = head.getInt32(8);
    final height = head.getInt32(12);
    final length = head.getInt32(16);
    final mask = const ZlibCodec().decode(_file.readSync(length), maxOutputSize: width * height);
    _loaded = lo;
    return _frame = (width, height, mask);
  }

  void close() => _file.closeSync();
}
