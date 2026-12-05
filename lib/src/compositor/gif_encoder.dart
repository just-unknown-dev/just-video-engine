import 'dart:math' as math;
import 'dart:typed_data';

/// Writes a looping animated GIF: one global 256-colour palette, frames mapped
/// to it with light ordered dithering, LZW-compressed. A port of the Android
/// engine's `GifEncoder`.
class GifEncoder {
  GifEncoder(this._write, this.width, this.height, List<int> palette, int delayMs)
    : _delayCs = math.max(2, (delayMs + 5) ~/ 10) {
    for (var i = 0; i < 256; i++) {
      _colors[i] = i < palette.length ? palette[i] & 0xFFFFFF : 0;
    }
    final head = BytesBuilder()
      ..add('GIF89a'.codeUnits)
      ..add(_short(width))
      ..add(_short(height))
      ..add(const [0xF7, 0, 0]); // global table, 8-bit colour resolution, 256 entries
    for (final c in _colors) {
      head.add([c >> 16 & 0xFF, c >> 8 & 0xFF, c & 0xFF]);
    }
    // Loop forever.
    head
      ..add(const [0x21, 0xFF, 0x0B])
      ..add('NETSCAPE2.0'.codeUnits)
      ..add(const [0x03, 0x01, 0x00, 0x00, 0x00]);
    _write(head.takeBytes());
  }

  final void Function(Uint8List bytes) _write;
  final int width;
  final int height;
  final int _delayCs;
  final Int32List _colors = Int32List(256);

  /// RGB555 → palette index, filled lazily.
  final Int16List _lookup = Int16List(1 << 15)..fillRange(0, 1 << 15, -1);
  late final Uint8List _indices = Uint8List(width * height);

  static const _bayer = [0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5];

  /// Adds a frame of RGBA pixels (rows top first).
  void addFrame(Uint8List rgba) {
    for (var y = 0; y < height; y++) {
      for (var x = 0; x < width; x++) {
        final p = (y * width + x) * 4;
        final d = _bayer[(y & 3) * 4 + (x & 3)] - 8;
        final r = (rgba[p] + d).clamp(0, 255);
        final g = (rgba[p + 1] + d).clamp(0, 255);
        final b = (rgba[p + 2] + d).clamp(0, 255);
        _indices[y * width + x] = _indexOf(r, g, b);
      }
    }
    final frame = BytesBuilder()
      ..add(const [0x21, 0xF9, 0x04, 0x04])
      ..add(_short(_delayCs))
      ..add(const [0, 0, 0x2C])
      ..add(_short(0))
      ..add(_short(0))
      ..add(_short(width))
      ..add(_short(height))
      ..addByte(0);
    _Lzw(frame).encode(_indices);
    _write(frame.takeBytes());
  }

  /// Ends the file.
  void close() => _write(Uint8List.fromList(const [0x3B]));

  int _indexOf(int r, int g, int b) {
    final key = (r >> 3 << 10) | (g >> 3 << 5) | (b >> 3);
    final cached = _lookup[key];
    if (cached >= 0) return cached;
    final cr = (r >> 3 << 3) + 4;
    final cg = (g >> 3 << 3) + 4;
    final cb = (b >> 3 << 3) + 4;
    var best = 0;
    var bestD = 0x7FFFFFFF;
    for (var i = 0; i < 256; i++) {
      final c = _colors[i];
      final dr = (c >> 16 & 0xFF) - cr;
      final dg = (c >> 8 & 0xFF) - cg;
      final db = (c & 0xFF) - cb;
      final dist = 3 * dr * dr + 4 * dg * dg + 2 * db * db;
      if (dist < bestD) {
        bestD = dist;
        best = i;
      }
    }
    _lookup[key] = best;
    return best;
  }

  static List<int> _short(int v) => [v & 0xFF, v >> 8 & 0xFF];

  /// Median-cut palette of up to [count] colours from sample pixels (0xRRGGBB).
  static List<int> palette(List<int> samples, {int count = 256}) {
    if (samples.isEmpty) return List.filled(count, 0);
    final boxes = [_Box(samples)];
    while (boxes.length < count) {
      _Box? box;
      for (final b in boxes) {
        if (b.pixels.length > 1 &&
            b.range > 0 &&
            (box == null || b.range * b.pixels.length > box.range * box.pixels.length)) {
          box = b;
        }
      }
      if (box == null) break;
      final shift = switch (box.channel) {
        0 => 16,
        1 => 8,
        _ => 0,
      };
      final sorted = List.of(box.pixels)..sort((a, b) => (a >> shift & 0xFF) - (b >> shift & 0xFF));
      final mid = sorted.length ~/ 2;
      boxes
        ..remove(box)
        ..add(_Box(sorted.sublist(0, mid)))
        ..add(_Box(sorted.sublist(mid)));
    }
    return [for (var i = 0; i < count; i++) i < boxes.length ? boxes[i].average() : 0];
  }

  /// Samples every [step]th pixel of RGBA [frame] for [palette].
  static void sample(Uint8List rgba, List<int> into, {int step = 7}) {
    for (var p = 0; p < rgba.length ~/ 4; p += step) {
      into.add(rgba[p * 4] << 16 | rgba[p * 4 + 1] << 8 | rgba[p * 4 + 2]);
    }
  }
}

class _Box {
  _Box(this.pixels) {
    var rMin = 255, rMax = 0, gMin = 255, gMax = 0, bMin = 255, bMax = 0;
    for (final p in pixels) {
      final r = p >> 16 & 0xFF;
      final g = p >> 8 & 0xFF;
      final b = p & 0xFF;
      if (r < rMin) rMin = r;
      if (r > rMax) rMax = r;
      if (g < gMin) gMin = g;
      if (g > gMax) gMax = g;
      if (b < bMin) bMin = b;
      if (b > bMax) bMax = b;
    }
    final rr = rMax - rMin;
    final gr = gMax - gMin;
    final br = bMax - bMin;
    range = math.max(rr, math.max(gr, br));
    channel = range == gr
        ? 1
        : range == rr
        ? 0
        : 2;
  }

  final List<int> pixels;
  late final int range;
  late final int channel;

  int average() {
    var r = 0, g = 0, b = 0;
    for (final p in pixels) {
      r += p >> 16 & 0xFF;
      g += p >> 8 & 0xFF;
      b += p & 0xFF;
    }
    final n = math.max(1, pixels.length);
    return (r ~/ n) << 16 | (g ~/ n) << 8 | b ~/ n;
  }
}

/// GIF-flavoured LZW with 8-bit pixels, written as ≤255-byte sub-blocks.
class _Lzw {
  _Lzw(this._out);

  final BytesBuilder _out;
  final Uint8List _block = Uint8List(255);
  int _blockSize = 0;
  int _bitBuffer = 0;
  int _bitCount = 0;

  static const _table = 1 << 14;

  void encode(Uint8List pixels) {
    const minCodeSize = 8;
    _out.addByte(minCodeSize);
    const clear = 1 << minCodeSize;
    const end = clear + 1;
    final keys = Int32List(_table)..fillRange(0, _table, -1);
    final values = Int32List(_table);
    var next = end + 1;
    var codeSize = minCodeSize + 1;
    _code(clear, codeSize);
    var prefix = pixels[0];
    for (var i = 1; i < pixels.length; i++) {
      final k = pixels[i];
      final key = prefix << 8 | k;
      var slot = ((key * 0x9E3779B1) & 0xFFFFFFFF) >> 18 & (_table - 1);
      var found = -1;
      while (keys[slot] != -1) {
        if (keys[slot] == key) {
          found = values[slot];
          break;
        }
        slot = (slot + 1) & (_table - 1);
      }
      if (found >= 0) {
        prefix = found;
        continue;
      }
      _code(prefix, codeSize);
      if (next < 4096) {
        keys[slot] = key;
        values[slot] = next;
        if (next == 1 << codeSize && codeSize < 12) codeSize++;
        next++;
      } else {
        _code(clear, codeSize);
        keys.fillRange(0, _table, -1);
        next = end + 1;
        codeSize = minCodeSize + 1;
      }
      prefix = k;
    }
    _code(prefix, codeSize);
    _code(end, codeSize);
    if (_bitCount > 0) _byte(_bitBuffer & 0xFF);
    _flush();
    _out.addByte(0);
  }

  void _code(int code, int size) {
    _bitBuffer |= code << _bitCount;
    _bitCount += size;
    while (_bitCount >= 8) {
      _byte(_bitBuffer & 0xFF);
      _bitBuffer >>= 8;
      _bitCount -= 8;
    }
  }

  void _byte(int b) {
    _block[_blockSize++] = b;
    if (_blockSize == 255) _flush();
  }

  void _flush() {
    if (_blockSize == 0) return;
    _out
      ..addByte(_blockSize)
      ..add(Uint8List.sublistView(_block, 0, _blockSize));
    _blockSize = 0;
  }
}
