import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

/// Random access to a file's bytes (a `File` on the web, a buffer in tests).
typedef ReadBytes = Future<Uint8List> Function(int offset, int length);

/// A sample of an MP4 track.
class Mp4Sample {
  const Mp4Sample(this.offset, this.size, this.dts, this.cts, this.isSync);

  final int offset;
  final int size;

  /// Decode and composition times in the track's timescale.
  final int dts;
  final int cts;
  final bool isSync;
}

/// One track of an MP4/MOV file, as far as editing needs it.
class Mp4Track {
  Mp4Track({
    required this.id,
    required this.handler,
    required this.codec,
    required this.timescale,
    required this.duration,
    required this.width,
    required this.height,
    required this.rotation,
    required this.channels,
    required this.sampleRate,
    required this.config,
    required this.samples,
    this.editStart = 0,
  });

  final int id;

  /// `vide` or `soun`.
  final String handler;

  /// Sample entry type: `avc1`, `hvc1`, `mp4a`, `Opus`…
  final String codec;
  final int timescale;
  final int duration;
  final int width;
  final int height;

  /// Clockwise display rotation from the track matrix.
  final int rotation;
  final int channels;
  final int sampleRate;

  /// Decoder configuration: the `avcC`/`hvcC` record, or the AAC
  /// AudioSpecificConfig.
  final Uint8List? config;
  final List<Mp4Sample> samples;

  /// Media time (track timescale) where presentation starts, from the edit
  /// list: composition offsets and encoder priming are skipped this way.
  final int editStart;

  /// Presentation time of sample [i] in microseconds.
  int ptsUs(int i) => timescale == 0 ? 0 : ((samples[i].cts - editStart) * 1000000 / timescale).round();

  int get durationUs => timescale == 0 ? 0 : duration * 1000000 ~/ timescale;

  double get frameRate => duration <= 0 || samples.isEmpty ? 0 : samples.length * timescale / duration;
}

/// Reads the `moov` of an MP4/MOV: tracks, codecs, sample tables. Fragmented
/// files (`moof`) report their tracks without samples.
abstract final class Mp4Reader {
  static Future<List<Mp4Track>?> read(ReadBytes read, int length) async {
    var pos = 0;
    while (pos + 8 <= length) {
      final head = ByteData.sublistView(await read(pos, math.min(16, length - pos)));
      var size = head.getUint32(0);
      final type = _type(head, 4);
      var header = 8;
      if (size == 1) {
        size = _u64(head, 8);
        header = 16;
      } else if (size == 0) {
        size = length - pos;
      }
      if (size < header) return null;
      if (type == 'moov') {
        final moov = await read(pos + header, size - header);
        return _tracks(ByteData.sublistView(moov));
      }
      pos += size;
    }
    return null;
  }

  static String _type(ByteData d, int at) =>
      String.fromCharCodes([d.getUint8(at), d.getUint8(at + 1), d.getUint8(at + 2), d.getUint8(at + 3)]);

  static int _u64(ByteData d, int at) => d.getUint32(at) * 0x100000000 + d.getUint32(at + 4);

  /// Child boxes of [d] in `[start, end)`: type → (body start, body end).
  static Iterable<(String, int, int)> _boxes(ByteData d, int start, int end) sync* {
    var p = start;
    while (p + 8 <= end) {
      var size = d.getUint32(p);
      final type = _type(d, p + 4);
      var header = 8;
      if (size == 1) {
        size = _u64(d, p + 8);
        header = 16;
      } else if (size == 0) {
        size = end - p;
      }
      if (size < header || p + size > end) return;
      yield (type, p + header, p + size);
      p += size;
    }
  }

  static (int, int)? _find(ByteData d, int start, int end, String type) {
    for (final (t, s, e) in _boxes(d, start, end)) {
      if (t == type) return (s, e);
    }
    return null;
  }

  static List<Mp4Track> _tracks(ByteData d) {
    final out = <Mp4Track>[];
    for (final (type, s, e) in _boxes(d, 0, d.lengthInBytes)) {
      if (type != 'trak') continue;
      final t = _track(d, s, e);
      if (t != null) out.add(t);
    }
    return out;
  }

  static Mp4Track? _track(ByteData d, int s, int e) {
    final tkhd = _find(d, s, e, 'tkhd');
    final mdia = _find(d, s, e, 'mdia');
    if (tkhd == null || mdia == null) return null;
    final v = d.getUint8(tkhd.$1);
    final id = d.getUint32(tkhd.$1 + (v == 1 ? 20 : 12));
    final m = tkhd.$1 + (v == 1 ? 52 : 40);
    final a = d.getInt32(m);
    final b = d.getInt32(m + 4);
    final rotation = ((math.atan2(b.toDouble(), a.toDouble()) * 180 / math.pi).round() % 360 + 360) % 360;
    var editStart = 0;
    final edts = _find(d, s, e, 'edts');
    final elst = edts == null ? null : _find(d, edts.$1, edts.$2, 'elst');
    if (elst != null) {
      final ev = d.getUint8(elst.$1);
      final count = d.getUint32(elst.$1 + 4);
      for (var i = 0, p = elst.$1 + 8; i < count; i++, p += ev == 1 ? 20 : 12) {
        // Empty edits (media time -1) only delay the track.
        final mediaTime = ev == 1 ? d.getInt32(p + 8) * 0x100000000 + d.getUint32(p + 12) : d.getInt32(p + 4);
        if (mediaTime >= 0) {
          editStart = mediaTime;
          break;
        }
      }
    }

    final mdhd = _find(d, mdia.$1, mdia.$2, 'mdhd')!;
    final mv = d.getUint8(mdhd.$1);
    final timescale = d.getUint32(mdhd.$1 + (mv == 1 ? 20 : 12));
    final duration = mv == 1 ? _u64(d, mdhd.$1 + 24) : d.getUint32(mdhd.$1 + 16);
    final hdlr = _find(d, mdia.$1, mdia.$2, 'hdlr')!;
    final handler = _type(d, hdlr.$1 + 8);
    final minf = _find(d, mdia.$1, mdia.$2, 'minf');
    final stbl = minf == null ? null : _find(d, minf.$1, minf.$2, 'stbl');
    if (stbl == null) return null;

    var codec = '';
    var width = 0;
    var height = 0;
    var channels = 0;
    var sampleRate = 0;
    Uint8List? config;
    final stsd = _find(d, stbl.$1, stbl.$2, 'stsd');
    if (stsd != null) {
      for (final (type, es, ee) in _boxes(d, stsd.$1 + 8, stsd.$2)) {
        codec = type;
        if (handler == 'vide') {
          width = d.getUint16(es + 24);
          height = d.getUint16(es + 26);
          for (final (ct, cs, ce) in _boxes(d, es + 78, ee)) {
            if (ct == 'avcC' || ct == 'hvcC' || ct == 'vpcC' || ct == 'av1C') {
              config = Uint8List.sublistView(d, cs, ce);
            }
          }
        } else if (handler == 'soun') {
          channels = d.getUint16(es + 16);
          sampleRate = d.getUint32(es + 24) >> 16;
          for (final (ct, cs, ce) in _boxes(d, es + 28, ee)) {
            if (ct == 'esds') config = _audioSpecificConfig(d, cs + 4, ce);
            if (ct == 'dOps') config = Uint8List.sublistView(d, cs, ce);
          }
        }
        break;
      }
    }
    return Mp4Track(
      id: id,
      handler: handler,
      codec: codec,
      timescale: timescale,
      duration: duration,
      width: width,
      height: height,
      rotation: rotation,
      channels: channels,
      sampleRate: sampleRate,
      config: config,
      samples: _samples(d, stbl.$1, stbl.$2),
      editStart: editStart,
    );
  }

  /// The DecoderSpecificInfo inside an `esds` ES_Descriptor.
  static Uint8List? _audioSpecificConfig(ByteData d, int s, int e) {
    var p = s;
    (int, int) descriptor() {
      final tag = d.getUint8(p++);
      var len = 0;
      for (var i = 0; i < 4; i++) {
        final b = d.getUint8(p++);
        len = len << 7 | (b & 0x7F);
        if (b & 0x80 == 0) break;
      }
      return (tag, len);
    }

    while (p < e) {
      final (tag, len) = descriptor();
      if (tag == 3) {
        final flags = d.getUint8(p + 2);
        p += 3;
        if (flags & 0x80 != 0) p += 2;
        if (flags & 0x40 != 0) p += 1 + d.getUint8(p);
        if (flags & 0x20 != 0) p += 2;
      } else if (tag == 4) {
        p += 13;
      } else if (tag == 5) {
        return Uint8List.sublistView(d, p, p + len);
      } else {
        p += len;
      }
    }
    return null;
  }

  static List<Mp4Sample> _samples(ByteData d, int s, int e) {
    final boxes = {for (final (t, bs, be) in _boxes(d, s, e)) t: (bs, be)};
    final stsz = boxes['stsz'];
    final stco = boxes['stco'] ?? boxes['co64'];
    final stsc = boxes['stsc'];
    final stts = boxes['stts'];
    if (stsz == null || stco == null || stsc == null || stts == null) return const [];
    // Sizes.
    final fixed = d.getUint32(stsz.$1 + 4);
    final count = d.getUint32(stsz.$1 + 8);
    final sizes = [for (var i = 0; i < count; i++) fixed != 0 ? fixed : d.getUint32(stsz.$1 + 12 + i * 4)];
    // Chunk offsets.
    final co64 = boxes.containsKey('co64');
    final chunks = d.getUint32(stco.$1 + 4);
    final chunkOffsets = [
      for (var i = 0; i < chunks; i++) co64 ? _u64(d, stco.$1 + 8 + i * 8) : d.getUint32(stco.$1 + 8 + i * 4),
    ];
    // Samples per chunk.
    final entries = d.getUint32(stsc.$1 + 4);
    final perChunk = List<int>.filled(chunks, 0);
    for (var i = 0; i < entries; i++) {
      final first = d.getUint32(stsc.$1 + 8 + i * 12) - 1;
      final n = d.getUint32(stsc.$1 + 12 + i * 12);
      final next = i + 1 < entries ? d.getUint32(stsc.$1 + 8 + (i + 1) * 12) - 1 : chunks;
      for (var c = first; c < next && c < chunks; c++) {
        perChunk[c] = n;
      }
    }
    // Decode times.
    final dts = <int>[];
    var t = 0;
    final sttsCount = d.getUint32(stts.$1 + 4);
    for (var i = 0; i < sttsCount && dts.length < count; i++) {
      final n = d.getUint32(stts.$1 + 8 + i * 8);
      final delta = d.getUint32(stts.$1 + 12 + i * 8);
      for (var k = 0; k < n && dts.length < count; k++) {
        dts.add(t);
        t += delta;
      }
    }
    while (dts.length < count) {
      dts.add(t);
    }
    // Composition offsets.
    final cts = List<int>.of(dts);
    final ctts = boxes['ctts'];
    if (ctts != null) {
      final version = d.getUint8(ctts.$1);
      var k = 0;
      for (var i = 0; i < d.getUint32(ctts.$1 + 4); i++) {
        final n = d.getUint32(ctts.$1 + 8 + i * 8);
        final off = version == 1 ? d.getInt32(ctts.$1 + 12 + i * 8) : d.getUint32(ctts.$1 + 12 + i * 8);
        for (var j = 0; j < n && k < count; j++, k++) {
          cts[k] = dts[k] + off;
        }
      }
    }
    // Sync samples (all when absent).
    final stss = boxes['stss'];
    Set<int>? sync;
    if (stss != null) {
      sync = {for (var i = 0; i < d.getUint32(stss.$1 + 4); i++) d.getUint32(stss.$1 + 8 + i * 4) - 1};
    }
    final out = <Mp4Sample>[];
    var index = 0;
    for (var c = 0; c < chunks && index < count; c++) {
      var offset = chunkOffsets[c];
      for (var k = 0; k < perChunk[c] && index < count; k++) {
        out.add(Mp4Sample(offset, sizes[index], dts[index], cts[index], sync == null || sync.contains(index)));
        offset += sizes[index];
        index++;
      }
    }
    return out;
  }
}

/// Writes an MP4 with H.264 video and AAC or Opus audio from encoded samples
/// (WebCodecs output), `moov` first so it plays while downloading.
class Mp4Muxer {
  final List<_MuxTrack> _tracks = [];

  /// Adds an H.264 track ([avcC] is the decoder configuration record).
  int addVideoTrack({required int width, required int height, required Uint8List avcC}) {
    _tracks.add(_MuxTrack.video(width, height, avcC));
    return _tracks.length - 1;
  }

  /// Adds an AAC (`mp4a`, [config] = AudioSpecificConfig) or Opus track.
  int addAudioTrack({required int sampleRate, required int channels, required String codec, Uint8List? config}) {
    _tracks.add(_MuxTrack.audio(sampleRate, channels, codec, config));
    return _tracks.length - 1;
  }

  /// Adds a sample in decode order; times in microseconds.
  void addSample(int track, Uint8List data, {required int ptsUs, required int durationUs, required bool isSync}) {
    _tracks[track].samples.add(_MuxSample(data, ptsUs, durationUs, isSync));
  }

  /// The finished file.
  Uint8List finish() {
    for (final t in _tracks) {
      t.prepare();
    }
    // Interleave samples by time in mdat (one sample per chunk).
    final order = <(int, int)>[];
    final cursors = List<int>.filled(_tracks.length, 0);
    while (true) {
      var best = -1;
      var bestT = 0;
      for (var i = 0; i < _tracks.length; i++) {
        final c = cursors[i];
        if (c >= _tracks[i].samples.length) continue;
        final t = _tracks[i].dtsUs[c];
        if (best < 0 || t < bestT) {
          best = i;
          bestT = t;
        }
      }
      if (best < 0) break;
      order.add((best, cursors[best]++));
    }
    final mdatSize = 8 + order.fold<int>(0, (s, o) => s + _tracks[o.$1].samples[o.$2].data.length);
    final ftyp = _box('ftyp', [...ascii.encode('isom'), ..._u32(0x200), ...ascii.encode('isomiso2avc1mp41')]);
    // moov size does not depend on the offsets (co64 throughout).
    var moov = _moov(List<List<int>>.generate(_tracks.length, (i) => List.filled(_tracks[i].samples.length, 0)));
    final dataStart = ftyp.length + moov.length + 8;
    final offsets = List<List<int>>.generate(_tracks.length, (i) => List.filled(_tracks[i].samples.length, 0));
    var p = dataStart;
    for (final (t, s) in order) {
      offsets[t][s] = p;
      p += _tracks[t].samples[s].data.length;
    }
    moov = _moov(offsets);
    final out = BytesBuilder(copy: false)
      ..add(ftyp)
      ..add(moov)
      ..add(_u32(mdatSize))
      ..add(ascii.encode('mdat'));
    for (final (t, s) in order) {
      out.add(_tracks[t].samples[s].data);
    }
    return out.takeBytes();
  }

  Uint8List _moov(List<List<int>> offsets) {
    const movieScale = 1000;
    final duration = _tracks.fold<int>(0, (m, t) => math.max(m, t.durationUs)) * movieScale ~/ 1000000;
    final mvhd = _full('mvhd', 0, [
      ..._u32(0), ..._u32(0), ..._u32(movieScale), ..._u32(duration), //
      ..._u32(0x00010000), ..._u16(0x0100), ...List.filled(10, 0),
      ..._matrix, ...List.filled(24, 0), ..._u32(_tracks.length + 1),
    ]);
    return _box('moov', [
      ...mvhd,
      for (var i = 0; i < _tracks.length; i++) ..._tracks[i].trak(i + 1, movieScale, offsets[i]),
    ]);
  }
}

class _MuxSample {
  _MuxSample(this.data, this.ptsUs, this.durationUs, this.isSync);
  final Uint8List data;
  final int ptsUs;
  final int durationUs;
  final bool isSync;
}

class _MuxTrack {
  _MuxTrack.video(this.width, this.height, this.config)
    : isVideo = true,
      timescale = 90000,
      codec = 'avc1',
      sampleRate = 0,
      channels = 0;

  _MuxTrack.audio(this.sampleRate, this.channels, this.codec, this.config)
    : isVideo = false,
      timescale = sampleRate,
      width = 0,
      height = 0;

  final bool isVideo;
  final int timescale;
  final String codec;
  final int width;
  final int height;
  final int sampleRate;
  final int channels;
  final Uint8List? config;
  final List<_MuxSample> samples = [];

  /// Decode times (µs) and composition offsets (ticks), set by [prepare].
  List<int> dtsUs = const [];
  List<int> _durations = const [];
  List<int> _ctsOffsets = const [];
  int _shift = 0;

  int get durationUs => samples.isEmpty
      ? 0
      : samples.map((s) => s.ptsUs + s.durationUs).reduce(math.max) - (samples.map((s) => s.ptsUs).reduce(math.min));

  int _ticks(int us) => (us * timescale / 1000000).round();

  /// Decode times from the presentation times of samples in decode order:
  /// the i-th smallest pts, shifted so no composition offset is negative.
  void prepare() {
    final pts = [for (final s in samples) s.ptsUs];
    final sorted = List<int>.of(pts)..sort();
    var shift = 0;
    for (var i = 0; i < pts.length; i++) {
      shift = math.max(shift, sorted[i] - pts[i]);
    }
    _shift = shift;
    dtsUs = [for (var i = 0; i < pts.length; i++) sorted[i] - shift];
    final dts = [for (final t in dtsUs) _ticks(t)];
    _durations = [
      for (var i = 0; i < dts.length; i++)
        i + 1 < dts.length ? math.max(1, dts[i + 1] - dts[i]) : math.max(1, _ticks(samples[i].durationUs)),
    ];
    _ctsOffsets = [for (var i = 0; i < pts.length; i++) _ticks(pts[i]) - dts[i]];
  }

  List<int> trak(int id, int movieScale, List<int> offsets) {
    final mediaDuration = _durations.fold<int>(0, (a, b) => a + b);
    final movieDuration = durationUs * movieScale ~/ 1000000;
    final tkhd = _full('tkhd', 3, [
      ..._u32(0), ..._u32(0), ..._u32(id), ..._u32(0), ..._u32(movieDuration), //
      ...List.filled(8, 0), ..._u16(0), ..._u16(isVideo ? 0 : 1), ..._u16(isVideo ? 0 : 0x0100), ..._u16(0),
      ..._matrix, ..._u32(width << 16), ..._u32(height << 16),
    ]);
    // Present from the first frame although decoding starts earlier.
    final edts = _shift == 0
        ? <int>[]
        : _box(
            'edts',
            _full('elst', 0, [..._u32(1), ..._u32(movieDuration), ..._u32(_ticks(_shift)), ..._u32(0x00010000)]),
          );
    final mdhd = _full('mdhd', 0, [
      ..._u32(0),
      ..._u32(0),
      ..._u32(timescale),
      ..._u32(mediaDuration),
      ..._u16(0x55C4),
      ..._u16(0),
    ]);
    final hdlr = _full('hdlr', 0, [
      ..._u32(0),
      ...ascii.encode(isVideo ? 'vide' : 'soun'),
      ...List.filled(12, 0),
      ...ascii.encode(isVideo ? 'VideoHandler' : 'SoundHandler'),
      0,
    ]);
    final header = isVideo
        ? _full('vmhd', 1, [..._u16(0), ...List.filled(6, 0)])
        : _full('smhd', 0, [..._u16(0), ..._u16(0)]);
    final dinf = _box('dinf', _full('dref', 0, [..._u32(1), ..._full('url ', 1, const [])]));
    return _box('trak', [
      ...tkhd,
      ...edts,
      ..._box('mdia', [
        ...mdhd,
        ...hdlr,
        ..._box('minf', [...header, ...dinf, ..._stbl(offsets)]),
      ]),
    ]);
  }

  List<int> _stbl(List<int> offsets) {
    final stts = <int>[];
    var runs = 0;
    for (var i = 0; i < _durations.length;) {
      var j = i;
      while (j < _durations.length && _durations[j] == _durations[i]) {
        j++;
      }
      stts
        ..addAll(_u32(j - i))
        ..addAll(_u32(_durations[i]));
      runs++;
      i = j;
    }
    final hasCtts = _ctsOffsets.any((o) => o != 0);
    final ctts = <int>[];
    var cttsRuns = 0;
    if (hasCtts) {
      for (var i = 0; i < _ctsOffsets.length;) {
        var j = i;
        while (j < _ctsOffsets.length && _ctsOffsets[j] == _ctsOffsets[i]) {
          j++;
        }
        ctts
          ..addAll(_u32(j - i))
          ..addAll(_u32(_ctsOffsets[i]));
        cttsRuns++;
        i = j;
      }
    }
    final syncs = [
      for (var i = 0; i < samples.length; i++)
        if (samples[i].isSync) i + 1,
    ];
    return _box('stbl', [
      ..._full('stsd', 0, [..._u32(1), ..._sampleEntry()]),
      ..._full('stts', 0, [..._u32(runs), ...stts]),
      if (hasCtts) ..._full('ctts', 0, [..._u32(cttsRuns), ...ctts]),
      if (isVideo && syncs.length < samples.length)
        ..._full('stss', 0, [..._u32(syncs.length), for (final s in syncs) ..._u32(s)]),
      ..._full('stsc', 0, [..._u32(1), ..._u32(1), ..._u32(1), ..._u32(1)]),
      ..._full('stsz', 0, [..._u32(0), ..._u32(samples.length), for (final s in samples) ..._u32(s.data.length)]),
      ..._full('co64', 0, [..._u32(offsets.length), for (final o in offsets) ..._u64(o)]),
    ]);
  }

  List<int> _sampleEntry() {
    if (isVideo) {
      return _box('avc1', [
        ...List.filled(6, 0), ..._u16(1), // SampleEntry
        ...List.filled(16, 0), ..._u16(width), ..._u16(height),
        ..._u32(0x00480000), ..._u32(0x00480000), ..._u32(0), ..._u16(1),
        ...List.filled(32, 0), ..._u16(0x0018), ..._u16(0xFFFF),
        ..._box('avcC', config!),
      ]);
    }
    final audio = [
      ...List.filled(6, 0), ..._u16(1), //
      ...List.filled(8, 0), ..._u16(channels), ..._u16(16), ..._u16(0), ..._u16(0), ..._u32(sampleRate << 16),
    ];
    if (codec == 'Opus') {
      // OpusSpecificBox: version, channels, pre-skip, input rate, gain, mapping
      // family; the pre-skip from the encoder's OpusHead when it gave one.
      final head = config;
      final preSkip =
          head != null && head.length >= 12 && ascii.decode(head.sublist(0, 8), allowInvalid: true) == 'OpusHead'
          ? head[10] | head[11] << 8
          : 312;
      return _box('Opus', [
        ...audio,
        ..._box('dOps', [0, channels, ..._u16(preSkip), ..._u32(sampleRate), ..._u16(0), 0]),
      ]);
    }
    final asc = config ?? const <int>[];
    List<int> descriptor(int tag, List<int> body) => [tag, 0x80, 0x80, 0x80, body.length, ...body];
    final esds = descriptor(3, [
      ..._u16(1), 0, //
      ...descriptor(4, [0x40, 0x15, 0, 0, 0, ..._u32(256000), ..._u32(192000), ...descriptor(5, asc)]),
      ...descriptor(6, [0x02]),
    ]);
    return _box('mp4a', [...audio, ..._full('esds', 0, esds)]);
  }
}

const _matrix = [
  0,
  1,
  0,
  0,
  0,
  0,
  0,
  0,
  0,
  0,
  0,
  0,
  0,
  0,
  0,
  0,
  0,
  1,
  0,
  0,
  0,
  0,
  0,
  0,
  0,
  0,
  0,
  0,
  0,
  0,
  0,
  0,
  0x40,
  0,
  0,
  0,
];

List<int> _u16(int v) => [v >> 8 & 0xFF, v & 0xFF];
List<int> _u32(int v) => [v >> 24 & 0xFF, v >> 16 & 0xFF, v >> 8 & 0xFF, v & 0xFF];
List<int> _u64(int v) => [..._u32(v ~/ 0x100000000), ..._u32(v % 0x100000000)];

Uint8List _box(String type, List<int> body) {
  final out = Uint8List(8 + body.length);
  out.setAll(0, _u32(8 + body.length));
  out.setAll(4, ascii.encode(type));
  out.setAll(8, body);
  return out;
}

Uint8List _full(String type, int flags, List<int> body) =>
    _box(type, [0, flags >> 16 & 0xFF, flags >> 8 & 0xFF, flags & 0xFF, ...body]);
