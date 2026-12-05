import 'dart:typed_data';

import 'package:just_deflate/just_deflate.dart';

/// Encodes RGBA pixels (rows top first) as a PNG.
Uint8List encodePng(Uint8List rgba, int width, int height, {int level = 3}) {
  // Each row is preceded by its filter type; "up" filtering suits video.
  final raw = Uint8List(height * (width * 4 + 1));
  final stride = width * 4;
  for (var y = 0; y < height; y++) {
    final o = y * (stride + 1);
    raw[o] = y == 0 ? 0 : 2;
    final row = y * stride;
    if (y == 0) {
      raw.setRange(o + 1, o + 1 + stride, rgba, row);
    } else {
      for (var i = 0; i < stride; i++) {
        raw[o + 1 + i] = (rgba[row + i] - rgba[row - stride + i]) & 0xFF;
      }
    }
  }
  final out = BytesBuilder(copy: false)..add(const [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);
  void chunk(String type, List<int> data) {
    final head = ByteData(8)..setUint32(0, data.length);
    for (var i = 0; i < 4; i++) {
      head.setUint8(4 + i, type.codeUnitAt(i));
    }
    final typed = head.buffer.asUint8List(4, 4);
    out
      ..add(head.buffer.asUint8List())
      ..add(data);
    final crc = ByteData(4)..setUint32(0, crc32(data, crc32(typed)));
    out.add(crc.buffer.asUint8List());
  }

  final ihdr = ByteData(13)
    ..setUint32(0, width)
    ..setUint32(4, height)
    ..setUint8(8, 8) // bit depth
    ..setUint8(9, 6); // RGBA
  chunk('IHDR', ihdr.buffer.asUint8List());
  chunk('IDAT', ZlibCodec(level: level).encode(raw));
  chunk('IEND', const []);
  return out.toBytes();
}
