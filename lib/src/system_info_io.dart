import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// The computer's memory in bytes; 0 where unknown.
Future<({int total, int free})> systemMemory() async {
  try {
    if (Platform.isWindows) return _windowsMemory();
    if (Platform.isLinux || Platform.isAndroid) return _procMemory();
    if (Platform.isMacOS) return await _macMemory();
  } on Object {
    // Unknown.
  }
  return (total: 0, free: 0);
}

/// Free space on the volume holding [path] (which must exist), or null.
Future<int?> freeDiskBytes(String path) async {
  try {
    if (Platform.isWindows) return _windowsFreeDisk(path);
    final r = await Process.run('df', ['-k', path]);
    if (r.exitCode != 0) return null;
    final lines = (r.stdout as String).trim().split('\n');
    // Filesystem 1K-blocks Used Available Use% Mounted on (a long device name
    // can wrap the line, so count from the end).
    final cols = lines.last.trim().split(RegExp(r'\s+'));
    if (cols.length < 4) return null;
    final available = int.tryParse(cols[cols.length - 3]);
    return available == null ? null : available * 1024;
  } on Object {
    return null;
  }
}

({int total, int free}) _procMemory() {
  final info = File('/proc/meminfo').readAsLinesSync();
  int read(String key) {
    final line = info.firstWhere((l) => l.startsWith('$key:'), orElse: () => '');
    final kb = int.tryParse(RegExp(r'(\d+)').firstMatch(line)?.group(1) ?? '');
    return (kb ?? 0) * 1024;
  }

  return (total: read('MemTotal'), free: read('MemAvailable'));
}

Future<({int total, int free})> _macMemory() async {
  final total = int.tryParse(((await Process.run('sysctl', ['-n', 'hw.memsize'])).stdout as String).trim()) ?? 0;
  var free = 0;
  final vm = (await Process.run('vm_stat', [])).stdout as String;
  final page = int.tryParse(RegExp(r'page size of (\d+)').firstMatch(vm)?.group(1) ?? '') ?? 16384;
  for (final key in ['Pages free', 'Pages inactive', 'Pages speculative', 'Pages purgeable']) {
    final n = int.tryParse(RegExp('$key:\\s+(\\d+)').firstMatch(vm)?.group(1) ?? '');
    if (n != null) free += n * page;
  }
  return (total: total, free: free);
}

final class _MemoryStatusEx extends Struct {
  @Uint32()
  external int dwLength;
  @Uint32()
  external int dwMemoryLoad;
  @Uint64()
  external int ullTotalPhys;
  @Uint64()
  external int ullAvailPhys;
  @Uint64()
  external int ullTotalPageFile;
  @Uint64()
  external int ullAvailPageFile;
  @Uint64()
  external int ullTotalVirtual;
  @Uint64()
  external int ullAvailVirtual;
  @Uint64()
  external int ullAvailExtendedVirtual;
}

({int total, int free}) _windowsMemory() {
  final k32 = DynamicLibrary.open('kernel32.dll');
  final status = k32.lookupFunction<Int32 Function(Pointer<_MemoryStatusEx>), int Function(Pointer<_MemoryStatusEx>)>(
    'GlobalMemoryStatusEx',
  );
  final m = calloc<_MemoryStatusEx>();
  try {
    m.ref.dwLength = sizeOf<_MemoryStatusEx>();
    if (status(m) == 0) return (total: 0, free: 0);
    return (total: m.ref.ullTotalPhys, free: m.ref.ullAvailPhys);
  } finally {
    calloc.free(m);
  }
}

int? _windowsFreeDisk(String path) {
  final k32 = DynamicLibrary.open('kernel32.dll');
  final free = k32
      .lookupFunction<
        Int32 Function(Pointer<Utf16>, Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>),
        int Function(Pointer<Utf16>, Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>)
      >('GetDiskFreeSpaceExW');
  final p = path.toNativeUtf16();
  final available = calloc<Uint64>();
  try {
    return free(p, available, nullptr, nullptr) == 0 ? null : available.value;
  } finally {
    calloc
      ..free(p)
      ..free(available);
  }
}
