import 'dart:io';

import 'package:path/path.dart' as p;

/// Thrown when another instance of the app holds this Linux profile.
class AppAlreadyOpenException implements Exception {
  const AppAlreadyOpenException();

  @override
  String toString() => 'Planka is already open for this profile.';
}

/// Takes the lock that marks one live instance of a profile.
abstract class ProfileLock {
  /// Takes the lock without waiting. Returns false when another instance holds
  /// it, and throws for any other failure.
  Future<bool> acquire();
}

/// An exclusive lock on the lock file in a profile directory. The kernel holds
/// it until the process exits, so a crashed instance never leaves the profile
/// locked.
class FileProfileLock implements ProfileLock {
  FileProfileLock(this._dir, {this.log});

  final Directory _dir;
  final void Function(String message)? log;

  /// The handles stay open, since closing one releases its lock.
  static final _held = <RandomAccessFile>[];
  static final _heldPaths = <String>{};

  @override
  Future<bool> acquire() async {
    final path = File(
      '${_dir.path}/.lock',
    ).absolute.uri.normalizePath().toFilePath();
    if (!_heldPaths.add(path)) return false;

    RandomAccessFile? handle;
    var locked = false;
    try {
      try {
        await _dir.create(recursive: true);
      } on FileSystemException catch (e) {
        _logFailure('create directory', _dir.path, e);
        rethrow;
      }

      final lockFile = File('${_dir.path}/.lock');
      try {
        handle = await lockFile.open(mode: FileMode.write);
      } on FileSystemException catch (e) {
        _logFailure('open lock file', lockFile.path, e);
        rethrow;
      }

      try {
        await handle.lock(FileLock.exclusive);
      } on FileSystemException catch (e) {
        if (_heldByAnother(e)) return false;
        _logFailure('lock profile', lockFile.path, e);
        rethrow;
      }
      locked = true;
      _held.add(handle);
      return true;
    } finally {
      // Any failure, typed or not, must not leak the handle.
      if (!locked) {
        _heldPaths.remove(path);
        await handle?.close();
      }
    }
  }

  /// The kernel reports a lock another process holds as EAGAIN or EACCES.
  static bool _heldByAnother(FileSystemException e) {
    final code = e.osError?.errorCode;
    return code == 11 || code == 13;
  }

  void _logFailure(String operation, String path, FileSystemException error) {
    log?.call(
      'FileProfileLock $operation failed for ${p.basename(path)}: '
      'FileSystemException(${error.osError?.errorCode ?? 'unknown'})',
    );
  }
}
