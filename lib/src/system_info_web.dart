/// Browsers do not report the computer's memory.
Future<({int total, int free})> systemMemory() async => (total: 0, free: 0);

Future<int?> freeDiskBytes(String path) async => null;
