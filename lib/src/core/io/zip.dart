import 'dart:convert';
import 'dart:typed_data';

import 'package:just_deflate/just_deflate.dart';

/// Where a [ZipWriter] sends its bytes, in order.
abstract interface class ZipOutput {
  Future<void> add(List<int> bytes);
}

/// Random access to a ZIP file's bytes.
abstract interface class ZipInput {
  int get length;
  Future<Uint8List> read(int offset, int length);
}

/// An in-memory [ZipOutput] / [ZipInput] (tests, small archives, the web).
class ZipBytes implements ZipOutput, ZipInput {
  ZipBytes([Uint8List? bytes]) {
    if (bytes != null) _builder.add(bytes);
  }

  final _builder = BytesBuilder(copy: false);
  Uint8List? _bytes;

  Uint8List get bytes => _bytes ??= _builder.toBytes();

  @override
  Future<void> add(List<int> bytes) async {
    _builder.add(bytes);
    _bytes = null;
  }

  @override
  int get length => bytes.length;

  @override
  Future<Uint8List> read(int offset, int length) async =>
      Uint8List.sublistView(bytes, offset, offset + length);
}

/// One file in an archive.
class ZipEntry {
  const ZipEntry({
    required this.name,
    required this.method,
    required this.crc,
    required this.compressedSize,
    required this.size,
    required this.localHeaderOffset,
  });

  final String name;

  /// 0 stored, 8 deflated.
  final int method;
  final int crc;
  final int compressedSize;
  final int size;
  final int localHeaderOffset;

  bool get isDirectory => name.endsWith('/');
}

/// Streaming ZIP writer (PKWARE APPNOTE 6.3): small entries are deflated in
/// memory, large ones are streamed stored with a data descriptor, and ZIP64
/// records are written when sizes or offsets need them.
class ZipWriter {
  ZipWriter(this._out, {DateTime? modified})
    : _dosTime = _dos(modified ?? DateTime.now());

  final ZipOutput _out;
  final (int, int) _dosTime;
  final _entries = <ZipEntry>[];
  final _names = <String>{};
  int _offset = 0;
  bool _closed = false;

  int get bytesWritten => _offset;

  Future<void> _write(List<int> bytes) async {
    await _out.add(bytes);
    _offset += bytes.length;
  }

  /// Adds [data] under [name], deflated unless that does not make it smaller.
  Future<void> addBytes(
    String name,
    List<int> data, {
    bool compress = true,
  }) async {
    _begin(name);
    final crc = crc32(data);
    var method = 0;
    List<int> payload = data;
    if (compress && data.length > 64) {
      final packed = const DeflateCodec().encode(data);
      if (packed.length < data.length) {
        method = 8;
        payload = packed;
      }
    }
    final zip64 = data.length >= _max32;
    final offset = _offset;
    await _write(
      _localHeader(
        name,
        method: method,
        crc: crc,
        compressed: payload.length,
        size: data.length,
        zip64: zip64,
      ),
    );
    await _write(payload);
    _entries.add(
      ZipEntry(
        name: name,
        method: method,
        crc: crc,
        compressedSize: payload.length,
        size: data.length,
        localHeaderOffset: offset,
      ),
    );
  }

  /// Streams [data] stored under [name]. [sizeHint] (if known) decides
  /// whether ZIP64 sizes are needed; without it they are always used.
  Future<void> addStream(
    String name,
    Stream<List<int>> data, {
    int? sizeHint,
  }) async {
    _begin(name);
    final zip64 = sizeHint == null || sizeHint >= _max32;
    final offset = _offset;
    await _write(
      _localHeader(
        name,
        method: 0,
        crc: 0,
        compressed: 0,
        size: 0,
        zip64: zip64,
        descriptor: true,
      ),
    );
    var crc = 0;
    var size = 0;
    await for (final chunk in data) {
      crc = crc32(chunk, crc);
      size += chunk.length;
      await _write(chunk);
    }
    if (!zip64 && size >= _max32) {
      throw StateError(
        '$name grew past 4 GiB after it was started without ZIP64',
      );
    }
    final d = _Bytes()
      ..u32(0x08074b50)
      ..u32(crc);
    if (zip64) {
      d
        ..u64(size)
        ..u64(size);
    } else {
      d
        ..u32(size)
        ..u32(size);
    }
    await _write(d.bytes);
    _entries.add(
      ZipEntry(
        name: name,
        method: 0,
        crc: crc,
        compressedSize: size,
        size: size,
        localHeaderOffset: offset,
      ),
    );
  }

  /// Writes the central directory. The output is complete afterwards.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final start = _offset;
    for (final e in _entries) {
      await _write(_centralHeader(e));
    }
    final size = _offset - start;
    final count = _entries.length;
    final zip64 = start >= _max32 || size >= _max32 || count >= 0xFFFF;
    final out = _Bytes();
    if (zip64) {
      final record = _offset;
      out
        ..u32(0x06064b50)
        ..u64(44)
        ..u16(45)
        ..u16(45)
        ..u32(0)
        ..u32(0)
        ..u64(count)
        ..u64(count)
        ..u64(size)
        ..u64(start)
        ..u32(0x07064b50)
        ..u32(0)
        ..u64(record)
        ..u32(1);
    }
    out
      ..u32(0x06054b50)
      ..u16(0)
      ..u16(0)
      ..u16(zip64 ? 0xFFFF : count)
      ..u16(zip64 ? 0xFFFF : count)
      ..u32(zip64 ? _max32 : size)
      ..u32(zip64 ? _max32 : start)
      ..u16(0);
    await _write(out.bytes);
  }

  void _begin(String name) {
    if (_closed) throw StateError('ZipWriter is closed');
    if (!_names.add(name)) {
      throw ArgumentError.value(name, 'name', 'Duplicate entry');
    }
  }

  Uint8List _localHeader(
    String name, {
    required int method,
    required int crc,
    required int compressed,
    required int size,
    required bool zip64,
    bool descriptor = false,
  }) {
    final nameBytes = utf8.encode(name);
    final b = _Bytes()
      ..u32(0x04034b50)
      ..u16(zip64 ? 45 : 20)
      ..u16(0x0800 | (descriptor ? 0x08 : 0))
      ..u16(method)
      ..u16(_dosTime.$2)
      ..u16(_dosTime.$1)
      ..u32(crc)
      ..u32(zip64 ? _max32 : compressed)
      ..u32(zip64 ? _max32 : size)
      ..u16(nameBytes.length)
      ..u16(zip64 ? 20 : 0)
      ..add(nameBytes);
    if (zip64) {
      b
        ..u16(1)
        ..u16(16)
        ..u64(size)
        ..u64(compressed);
    }
    return b.bytes;
  }

  Uint8List _centralHeader(ZipEntry e) {
    final nameBytes = utf8.encode(e.name);
    final extra = _Bytes();
    if (e.size >= _max32) extra.u64(e.size);
    if (e.compressedSize >= _max32) extra.u64(e.compressedSize);
    if (e.localHeaderOffset >= _max32) extra.u64(e.localHeaderOffset);
    final hasExtra = extra.length > 0;
    final b = _Bytes()
      ..u32(0x02014b50)
      ..u16(hasExtra ? 45 : 20)
      ..u16(hasExtra ? 45 : 20)
      ..u16(0x0800)
      ..u16(e.method)
      ..u16(_dosTime.$2)
      ..u16(_dosTime.$1)
      ..u32(e.crc)
      ..u32(e.compressedSize >= _max32 ? _max32 : e.compressedSize)
      ..u32(e.size >= _max32 ? _max32 : e.size)
      ..u16(nameBytes.length)
      ..u16(hasExtra ? extra.length + 4 : 0)
      ..u16(0)
      ..u16(0)
      ..u16(0)
      ..u32(0)
      ..u32(e.localHeaderOffset >= _max32 ? _max32 : e.localHeaderOffset)
      ..add(nameBytes);
    if (hasExtra) {
      b
        ..u16(1)
        ..u16(extra.length)
        ..add(extra.bytes);
    }
    return b.bytes;
  }

  static (int, int) _dos(DateTime t) {
    final year = t.year.clamp(1980, 2107);
    return (
      ((year - 1980) << 9) | (t.month << 5) | t.day,
      (t.hour << 11) | (t.minute << 5) | (t.second ~/ 2),
    );
  }
}

/// Reads archives written by [ZipWriter] and by common tools.
class ZipReader {
  ZipReader._(this._input, this.entries);

  final ZipInput _input;
  final List<ZipEntry> entries;

  ZipEntry? operator [](String name) {
    for (final e in entries) {
      if (e.name == name) return e;
    }
    return null;
  }

  static Future<ZipReader> open(ZipInput input) async {
    final length = input.length;
    if (length < 22) {
      throw const FormatException('Not a ZIP archive (too short)');
    }
    final tailLength = length < 22 + 0xFFFF ? length : 22 + 0xFFFF;
    final tail = await input.read(length - tailLength, tailLength);
    final tv = ByteData.sublistView(tail);
    var eocd = -1;
    for (var i = tail.length - 22; i >= 0; i--) {
      if (tv.getUint32(i, Endian.little) == 0x06054b50) {
        eocd = i;
        break;
      }
    }
    if (eocd < 0) {
      throw const FormatException('Not a ZIP archive (no end record)');
    }
    var count = tv.getUint16(eocd + 10, Endian.little);
    var cdSize = tv.getUint32(eocd + 12, Endian.little);
    var cdOffset = tv.getUint32(eocd + 16, Endian.little);
    if (count == 0xFFFF || cdSize == _max32 || cdOffset == _max32) {
      final locatorAt = length - tailLength + eocd - 20;
      if (locatorAt < 0) throw const FormatException('Damaged ZIP64 archive');
      final locator = ByteData.sublistView(await input.read(locatorAt, 20));
      if (locator.getUint32(0, Endian.little) != 0x07064b50) {
        throw const FormatException('Damaged ZIP64 locator');
      }
      final recordAt = _u64(locator, 8);
      final record = ByteData.sublistView(await input.read(recordAt, 56));
      if (record.getUint32(0, Endian.little) != 0x06064b50) {
        throw const FormatException('Damaged ZIP64 record');
      }
      count = _u64(record, 32);
      cdSize = _u64(record, 40);
      cdOffset = _u64(record, 48);
    }
    if (cdOffset + cdSize > length) {
      throw const FormatException('Truncated ZIP archive');
    }
    final cd = await input.read(cdOffset, cdSize);
    final v = ByteData.sublistView(cd);
    final entries = <ZipEntry>[];
    var p = 0;
    for (var i = 0; i < count; i++) {
      if (p + 46 > cd.length || v.getUint32(p, Endian.little) != 0x02014b50) {
        throw const FormatException('Damaged ZIP central directory');
      }
      final method = v.getUint16(p + 10, Endian.little);
      final crc = v.getUint32(p + 16, Endian.little);
      var compressed = v.getUint32(p + 20, Endian.little);
      var size = v.getUint32(p + 24, Endian.little);
      final nameLength = v.getUint16(p + 28, Endian.little);
      final extraLength = v.getUint16(p + 30, Endian.little);
      final commentLength = v.getUint16(p + 32, Endian.little);
      var local = v.getUint32(p + 42, Endian.little);
      final name = utf8.decode(
        cd.sublist(p + 46, p + 46 + nameLength),
        allowMalformed: true,
      );
      // ZIP64 extra: the fields that overflowed, in order.
      var x = p + 46 + nameLength;
      final extraEnd = x + extraLength;
      while (x + 4 <= extraEnd) {
        final id = v.getUint16(x, Endian.little);
        final len = v.getUint16(x + 2, Endian.little);
        if (id == 1) {
          var f = x + 4;
          if (size == _max32) {
            size = _u64(v, f);
            f += 8;
          }
          if (compressed == _max32) {
            compressed = _u64(v, f);
            f += 8;
          }
          if (local == _max32) local = _u64(v, f);
        }
        x += 4 + len;
      }
      entries.add(
        ZipEntry(
          name: name,
          method: method,
          crc: crc,
          compressedSize: compressed,
          size: size,
          localHeaderOffset: local,
        ),
      );
      p = extraEnd + commentLength;
    }
    return ZipReader._(input, entries);
  }

  Future<int> _dataOffset(ZipEntry e) async {
    final h = ByteData.sublistView(await _input.read(e.localHeaderOffset, 30));
    if (h.getUint32(0, Endian.little) != 0x04034b50) {
      throw FormatException('Damaged entry ${e.name}');
    }
    return e.localHeaderOffset +
        30 +
        h.getUint16(26, Endian.little) +
        h.getUint16(28, Endian.little);
  }

  /// The whole (decompressed) entry. Throws if it is over [maxSize] or its
  /// checksum does not match.
  Future<Uint8List> readBytes(ZipEntry e, {int maxSize = 256 << 20}) async {
    if (e.size > maxSize) {
      throw FormatException('${e.name} is too large to read into memory');
    }
    final start = await _dataOffset(e);
    final raw = await _input.read(start, e.compressedSize);
    final data = switch (e.method) {
      0 => raw,
      8 => const DeflateCodec().decode(raw, maxOutputSize: maxSize),
      _ => throw FormatException(
        'Unsupported compression ${e.method} for ${e.name}',
      ),
    };
    if (crc32(data) != e.crc) {
      throw FormatException('Checksum mismatch in ${e.name}');
    }
    return data;
  }

  /// Streams a stored entry in chunks (deflated entries are read whole).
  /// The checksum is verified at the end.
  Stream<Uint8List> openRead(ZipEntry e, {int chunkSize = 1 << 20}) async* {
    if (e.method != 0) {
      yield await readBytes(e);
      return;
    }
    final start = await _dataOffset(e);
    var crc = 0;
    for (var done = 0; done < e.size;) {
      final n = e.size - done < chunkSize ? e.size - done : chunkSize;
      final chunk = await _input.read(start + done, n);
      crc = crc32(chunk, crc);
      done += n;
      yield chunk;
    }
    if (crc != e.crc) throw FormatException('Checksum mismatch in ${e.name}');
  }
}

const _max32 = 0xFFFFFFFF;

int _u64(ByteData v, int at) =>
    v.getUint32(at, Endian.little) +
    v.getUint32(at + 4, Endian.little) * 0x100000000;

class _Bytes {
  final _b = BytesBuilder();

  int get length => _b.length;
  Uint8List get bytes => _b.toBytes();

  void add(List<int> bytes) => _b.add(bytes);
  void u16(int v) => _b.add([v & 0xFF, (v >> 8) & 0xFF]);
  void u32(int v) =>
      _b.add([v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF]);
  void u64(int v) {
    u32(v & 0xFFFFFFFF);
    u32(v ~/ 0x100000000);
  }
}
