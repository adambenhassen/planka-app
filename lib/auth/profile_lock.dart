import 'dart:io';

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
  FileProfileLock(this._dir);

  final Directory _dir;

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
      await _dir.create(recursive: true);
      handle = await File('${_dir.path}/.lock').open(mode: FileMode.write);
      await handle.lock(FileLock.exclusive);
      locked = true;
      _held.add(handle);
      return true;
    } on FileSystemException catch (e) {
      if (_heldByAnother(e)) return false;
      rethrow;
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
}
