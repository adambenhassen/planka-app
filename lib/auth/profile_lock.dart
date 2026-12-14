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

  @override
  Future<bool> acquire() async {
    await _dir.create(recursive: true);
    final handle = await File('${_dir.path}/.lock').open(mode: FileMode.write);
    try {
      await handle.lock(FileLock.exclusive);
    } on FileSystemException catch (e) {
      await handle.close();
      if (_heldByAnother(e)) return false;
      rethrow;
    }
    _held.add(handle);
    return true;
  }

  /// The kernel reports a lock another process holds as EAGAIN or EACCES.
  static bool _heldByAnother(FileSystemException e) {
    final code = e.osError?.errorCode;
    return code == 11 || code == 13;
  }
}
