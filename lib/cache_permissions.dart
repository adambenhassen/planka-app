import 'dart:io';
import 'dart:math';

import 'security_redaction.dart';

/// Owner-only permissions for the board and image caches.
///
/// Dart's stdlib cannot create a file or directory with a mode, so the mode is
/// set with chmod after creation. Creating a file inside an already owner-only
/// directory keeps the brief default-mode window unreachable by other users.
///
/// Only Linux and macOS are restricted. Windows uses a different permission
/// model, and iOS and Android keep their caches in app-private sandboxes.
bool get cachePermissionsApply => Platform.isLinux || Platform.isMacOS;

/// A cache entry could not be made owner-only, or is not the kind of entry the
/// cache expects. Readers treat it as a miss and log it with its stack.
class CachePermissionException extends StateError {
  CachePermissionException(super.message);
}

const _ownerDirectoryMode = 0x1C0; // 0700
const _ownerFileMode = 0x180; // 0600
const _permissionBits = 0x1FF;

/// Sets [path] to 0700 when it is an existing directory.
Future<void> restrictCacheDirectory(String path) =>
    _restrict(path, FileSystemEntityType.directory, _ownerDirectoryMode);

/// Sets [path] to 0600 when it is an existing file. A missing path is a no-op.
Future<void> restrictCacheFile(String path) =>
    _restrict(path, FileSystemEntityType.file, _ownerFileMode);

/// Writes [contents] to [file], creating it owner-only when it does not exist
/// and restricting it first when it already exists with another mode.
Future<void> writeCacheFile(File file, String contents) async {
  if (!cachePermissionsApply) {
    await file.writeAsString(contents);
    return;
  }
  if (!await file.exists()) await file.create();
  await restrictCacheFile(file.path);
  await file.writeAsString(contents);
}

/// Restricts [root] and every directory and file beneath it. Symbolic links
/// are skipped entirely: chmod follows links, so a link must never be used to
/// change the mode of a file outside the cache.
Future<void> restrictCacheTree(String root) async {
  if (!cachePermissionsApply) return;
  if (await FileSystemEntity.type(root, followLinks: false) ==
      FileSystemEntityType.notFound) {
    return;
  }
  await restrictCacheDirectory(root);
  final directories = <String>[];
  final files = <String>[];
  await for (final entry in Directory(
    root,
  ).list(recursive: true, followLinks: false)) {
    if (entry is Directory) {
      directories.add(entry.path);
    } else if (entry is File) {
      files.add(entry.path);
    }
  }
  await _restrictAll(
    directories,
    FileSystemEntityType.directory,
    _ownerDirectoryMode,
  );
  await _restrictAll(files, FileSystemEntityType.file, _ownerFileMode);
}

/// Paths per chmod process. Keeps each command line well under the argument
/// limit while still avoiding one process per legacy file.
const _chmodBatchSize = 256;

/// Restricts many entries of one [expected] type. Each entry is type-checked
/// and mode-checked first, then the ones that need a change share one chmod
/// process per batch.
Future<void> _restrictAll(
  List<String> paths,
  FileSystemEntityType expected,
  int mode,
) async {
  final stale = <String>[];
  for (final path in paths) {
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) continue;
    if (type != expected) {
      throw _unexpectedType(path, expected);
    }
    if ((await FileStat.stat(path)).mode & _permissionBits != mode) {
      stale.add(path);
    }
  }
  for (var i = 0; i < stale.length; i += _chmodBatchSize) {
    final end = min(i + _chmodBatchSize, stale.length);
    await _chmod(stale.sublist(i, end), expected, mode);
  }
}

/// Receives each path before its mode is checked. Tests count these to see how
/// often a cache's permissions are checked.
void Function(String path) permissionCheckObserver = (_) {};

Future<void> _restrict(
  String path,
  FileSystemEntityType expected,
  int mode,
) async {
  if (!cachePermissionsApply) return;
  permissionCheckObserver(path);
  final type = await FileSystemEntity.type(path, followLinks: false);
  if (type == FileSystemEntityType.notFound) return;
  if (type != expected) {
    throw _unexpectedType(path, expected);
  }
  if ((await FileStat.stat(path)).mode & _permissionBits == mode) return;
  await _chmod([path], expected, mode);
}

/// Runs chmod. Tests replace it to remove a path between the stat and the
/// change, the race that [_chmod] must tolerate.
Future<ProcessResult> Function(String executable, List<String> arguments)
chmodProcess = Process.run;

/// chmod fails the whole call when one path disappears after it was checked,
/// although it still changes the others. A path that is gone, or already has
/// [mode], counts as restricted. Anything else is a real failure.
Future<void> _chmod(
  List<String> paths,
  FileSystemEntityType expected,
  int mode,
) async {
  final result = await chmodProcess('chmod', [
    mode.toRadixString(8),
    ...paths,
  ]);
  if (result.exitCode == 0) return;
  for (final path in paths) {
    if (!await _isRestricted(path, expected, mode)) {
      throw CachePermissionException(
        'Cache permissions could not be restricted: '
        '${redactDiagnostic(path)} to ${mode.toRadixString(8)}: '
        '${redactDiagnostic(result.stderr)}',
      );
    }
  }
}

CachePermissionException _unexpectedType(
  String path,
  FileSystemEntityType expected,
) => CachePermissionException(
  'Cache entry ${redactDiagnostic(path)} is not a '
  '${expected == FileSystemEntityType.directory ? 'directory' : 'file'}',
);

Future<bool> _isRestricted(
  String path,
  FileSystemEntityType expected,
  int mode,
) async {
  final type = await FileSystemEntity.type(path, followLinks: false);
  if (type == FileSystemEntityType.notFound) return true;
  if (type != expected) return false;
  return (await FileStat.stat(path)).mode & _permissionBits == mode;
}

/// Restricts a metadata index at [index] and the sidecar files SQLite creates
/// beside it. A missing file is a no-op.
Future<void> restrictCacheIndex(String index) async {
  for (final suffix in const ['', '-journal', '-wal', '-shm']) {
    await restrictCacheFile('$index$suffix');
  }
}
