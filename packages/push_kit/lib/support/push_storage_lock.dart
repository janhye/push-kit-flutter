import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// The enclosing directory survives atomic state file renames. Each operation
/// gets its own open file description, even in another engine in this process.
/// Never wait for a network response while holding this lock.
class PushStorageLock {
  static final _lib = DynamicLibrary.process();
  static final _open = _lib
      .lookupFunction<
        Int32 Function(Pointer<Utf8>, Int32),
        int Function(Pointer<Utf8>, int)
      >('open');
  static final _flock = _lib
      .lookupFunction<Int32 Function(Int32, Int32), int Function(int, int)>(
        'flock',
      );
  static final _close = _lib
      .lookupFunction<Int32 Function(Int32), int Function(int)>('close');
  static const _exclusive = 2, _nonblocking = 4;
  static Future<T> run<T>(Directory root, Future<T> Function() work) async {
    final path = root.path.toNativeUtf8();
    final int fd;
    try {
      fd = _open(path, 0); // O_RDONLY
    } finally {
      malloc.free(path);
    }
    if (fd < 0) throw const FileSystemException('Cannot open push storage');
    try {
      final timer = Stopwatch()..start();
      while (_flock(fd, _exclusive | _nonblocking) != 0) {
        if (timer.elapsed > const Duration(seconds: 5)) {
          throw const FileSystemException('Push storage busy');
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      return await work();
    } finally {
      _close(fd);
    }
  }
}
