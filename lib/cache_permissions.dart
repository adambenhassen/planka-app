import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'cache_log.dart';
import 'security_redaction.dart';

/// Owner-only permissions for the board and image caches.
///
/// Dart's stdlib cannot create a file or directory with a mode, so the mode is
/// set with chmod after creation. Creating a file inside an already owner-only
/// directory keeps the brief default-mode window unreachable by other users.
///
/// Only Linux and macOS are restricted. Windows uses a different permission
/// model, and iOS and Android keep their caches in app-private sandboxes.
bool get cachePermissionsApply {
  final os = cachePlatformName();
  return os == 'linux' || os == 'macos';
}

/// The operating system name that decides whether caches are restricted and
/// where the default image cache lives. Tests replace it, because the test
/// host is always Linux or macOS.
String Function() cachePlatformName = () => Platform.operatingSystem;

/// The application support directory that every cache lives under. On Linux
/// path_provider honours XDG_DATA_HOME, which can point into the shared
/// temporary directory. Every cache resolves its base here, so all of them
/// move together: a base in a shared temporary directory falls back to the
/// user's private data directory instead.
Future<Directory> cacheSupportDirectory() async {
  final support = await getApplicationSupportDirectory();
  if (!await isSharedTemporaryLocation(support.path)) return support;
  final fallback = await cacheFallbackDirectory(p.basename(support.path));
  if (await isSharedTemporaryLocation(fallback.path)) {
    throw CachePermissionException(
      'Cache fallback ${redactDiagnostic(fallback.path)} is in a shared '
      'temporary directory',
    );
  }
  debugPrint(
    'Cache directory is in a shared temporary directory; using '
    '${redactDiagnostic(fallback.path)}',
  );
  await _migrateSharedSupportOnce(support, fallback);
  return fallback;
}

/// Resolves the private fallback for [appName]. Replaced in tests so they do
/// not write into the real home directory.
Future<Directory> Function(String appName) cacheFallbackDirectory =
    _userDataDirectory;

/// The home directory the fallback is built from. Replaced in tests, which
/// cannot change the process environment.
String? Function() homeDirectory = () => Platform.environment['HOME'];

Future<Directory> _userDataDirectory(String appName) async {
  final home = homeDirectory();
  if (home == null || home.isEmpty) {
    throw CachePermissionException('No home directory for the cache fallback');
  }
  final directory = Directory(p.join(home, '.local', 'share', appName));
  if (await isSharedTemporaryLocation(directory.path)) {
    throw CachePermissionException(
      'Cache fallback ${redactDiagnostic(directory.path)} is in a shared '
      'temporary directory',
    );
  }
  return directory;
}

const _sharedTemporaryRoots = ['/tmp', '/var/tmp'];

/// Whether [path] is the shared temporary directory or lies inside it. Other
/// local users can write there, so no cache may live under it.
bool isSharedTemporaryPath(String path) => _sharedTemporaryRoots.any(
  (shared) => p.equals(shared, path) || p.isWithin(shared, path),
);

/// Whether [path], once every symbolic link in it is resolved, lies in shared
/// temporary storage. A link in an ancestor can redirect a path that looks
/// private, so the resolved location is what counts. The roots are resolved
/// too, because /tmp is itself a link on macOS.
Future<bool> isSharedTemporaryLocation(String path) async {
  if (isSharedTemporaryPath(path)) return true;
  final resolved = await _resolveLinks(path);
  if (isSharedTemporaryPath(resolved)) return true;
  for (final root in _sharedTemporaryRoots) {
    final realRoot = await _resolveLinks(root);
    if (p.equals(realRoot, resolved) || p.isWithin(realRoot, resolved)) {
      return true;
    }
  }
  return false;
}

/// [path] with its symbolic links resolved. A part that does not exist yet is
/// appended to the resolved nearest existing ancestor, so a link above it still
/// counts. A link that cannot be resolved, such as a dangling one, is refused:
/// creating through it would write to an unknown location.
Future<String> _resolveLinks(String path) async {
  var existing = p.normalize(path);
  final missing = <String>[];
  while (await FileSystemEntity.type(existing, followLinks: false) ==
      FileSystemEntityType.notFound) {
    final parent = p.dirname(existing);
    if (parent == existing) break;
    missing.insert(0, p.basename(existing));
    existing = parent;
  }
  if (await FileSystemEntity.type(existing, followLinks: false) !=
      FileSystemEntityType.notFound) {
    try {
      existing = await File(existing).resolveSymbolicLinks();
    } catch (_) {
      throw CachePermissionException(
        'Cache location ${redactDiagnostic(path)} cannot be resolved',
      );
    }
  }
  return p.joinAll([existing, ...missing]);
}

/// Sessions that migrated the same old support directory, keyed by its path,
/// so the migration runs once per process.
final _sharedSupportMigrations = <String, Future<void>>{};

Future<void> _migrateSharedSupportOnce(Directory from, Directory to) =>
    _sharedSupportMigrations.putIfAbsent(
      '${from.path}\u0000${to.path}',
      () => _migrateSharedSupport(from, to),
    );

/// Moves the cache an earlier build left in the shared support directory [from]
/// into [to]. A symlink at [from] is resolved only when its target is also in
/// shared temporary storage. Board roots move: each regular file owned by the
/// current user is copied owner-only, unless the same file already exists in
/// [to], and the old root is then removed. Image entries and links within the
/// support tree are removed without following links.
///
/// This never throws. An entry that cannot be moved or removed is logged, and
/// the next launch tries it again. Startup is not blocked by it.
Future<void> _migrateSharedSupport(Directory from, Directory to) async {
  try {
    final resolvedFrom = await _resolveLinks(from.path);
    if (!await isSharedTemporaryLocation(resolvedFrom) ||
        await _isSharedTemporaryRoot(resolvedFrom)) {
      return;
    }
    final source = Directory(resolvedFrom);
    final type = await FileSystemEntity.type(source.path, followLinks: false);
    if (type != FileSystemEntityType.directory) return;
    // Created owner-only here, so the directories beneath it are not made under
    // a base that was left at the default mode.
    await _createRestrictedDirectory(to.path);
    final entries = await source.list(followLinks: false).toList();
    for (final entry in entries) {
      final name = p.basename(entry.path);
      try {
        final entryType = await FileSystemEntity.type(
          entry.path,
          followLinks: false,
        );
        if (entryType == FileSystemEntityType.link ||
            name.startsWith(_imageCachePrefix)) {
          await _removeWithoutFollowing(entry.path);
        } else if (entryType == FileSystemEntityType.directory &&
            name.startsWith(_boardCachePrefix)) {
          await _moveBoardRoot(entry.path, to);
        }
      } catch (error, stackTrace) {
        logCacheFailure(
          'shared cache entry not migrated',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }
  } catch (error, stackTrace) {
    logCacheFailure(
      'shared cache migration incomplete',
      error: error,
      stackTrace: stackTrace,
    );
  }
}

Future<bool> _isSharedTemporaryRoot(String path) async {
  for (final root in _sharedTemporaryRoots) {
    if (p.equals(path, await _resolveLinks(root))) return true;
  }
  return false;
}

/// Name prefixes of the entries an earlier build wrote into the support
/// directory: the board roots and the image index with its namespaces.
const _boardCachePrefix = 'envelope_cache';
const _imageCachePrefix = 'planka-images-';

Future<void> _moveBoardRoot(String rootPath, Directory to) async {
  final directories = <String>[];
  final files = <String>[];
  await for (final entry in Directory(
    rootPath,
  ).list(recursive: true, followLinks: false)) {
    if (entry is Directory) {
      directories.add(entry.path);
    } else if (entry is File) {
      files.add(entry.path);
    }
  }
  final owned = await _filesOwnedByCurrentUser(files);
  final destination = p.join(to.path, p.basename(rootPath));
  await _createRestrictedDirectory(destination);
  directories.sort();
  for (final directory in directories) {
    await _createRestrictedDirectory(
      p.join(destination, p.relative(directory, from: rootPath)),
    );
  }
  for (final file in files) {
    if (!owned.contains(file)) continue;
    final target = p.join(destination, p.relative(file, from: rootPath));
    if (await FileSystemEntity.type(target, followLinks: false) !=
        FileSystemEntityType.notFound) {
      continue;
    }
    await writeCacheFile(File(target), await File(file).readAsString());
  }
  await Directory(rootPath).delete(recursive: true);
}

Future<void> _createRestrictedDirectory(String path) async {
  await Directory(path).create(recursive: true);
  await restrictCacheDirectory(path);
}

/// The files that the current user owns. Dart does not expose an owner, so
/// `stat` reports it. A file whose owner cannot be read is not owned.
Future<Set<String>> _filesOwnedByCurrentUser(List<String> paths) async {
  final owned = <String>{};
  if (paths.isEmpty) return owned;
  final id = await Process.run('id', ['-u']);
  if (id.exitCode != 0) return owned;
  final uid = (id.stdout as String).trim();
  for (final path in paths) {
    final arguments = cachePlatformName() == 'macos'
        ? ['-f', '%u', path]
        : ['-c', '%u', '--', path];
    final stat = await Process.run('stat', arguments);
    if (stat.exitCode == 0 && (stat.stdout as String).trim() == uid) {
      owned.add(path);
    }
  }
  return owned;
}

/// Removes [path] by its own type. A link is removed, never followed.
Future<void> _removeWithoutFollowing(String path) async {
  switch (await FileSystemEntity.type(path, followLinks: false)) {
    case FileSystemEntityType.link:
      await Link(path).delete();
    case FileSystemEntityType.directory:
      await Directory(path).delete(recursive: true);
    case FileSystemEntityType.file:
      await File(path).delete();
    default:
      break;
  }
}

/// A cache entry could not be made owner-only, or is not the kind of entry the
/// cache expects. Readers treat it as a miss and log it with its stack.
///
/// It is not a [StateError]: that type marks programmer errors, and a
/// `catch (StateError)` must not swallow a permission failure. The message is
/// redacted here so no caller can leak a path or chmod output through it.
class CachePermissionException implements Exception {
  CachePermissionException(String message)
    : message = redactDiagnostic(message);

  final String message;

  @override
  String toString() => 'CachePermissionException: $message';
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

/// Writes [contents] to [file] owner-only. The bytes go to a temporary sibling
/// first, which is renamed over [file] only once it is restricted and checked.
/// The sibling is created empty and secured before any byte is written, and the
/// bytes go through the same handle, so no populated file ever exists at the
/// default mode, even when the restriction and the cleanup both fail. A file
/// that disappears during the chmod is not recreated at the default mode.
Future<void> writeCacheFile(File file, String contents) async {
  if (!cachePermissionsApply) {
    await file.writeAsString(contents);
    return;
  }
  final temporary = File(
    '${file.path}.${DateTime.now().microsecondsSinceEpoch}'
    '.${Random().nextInt(1 << 31)}.tmp',
  );
  try {
    final handle = await temporary.open(mode: FileMode.writeOnly);
    try {
      await restrictCacheFile(temporary.path);
      final mode = (await FileStat.stat(temporary.path)).mode & _permissionBits;
      if (mode != _ownerFileMode) {
        throw CachePermissionException(
          'Cache file ${redactDiagnostic(file.path)} was not restricted',
        );
      }
      await handle.writeString(contents);
    } finally {
      await handle.close();
    }
    await temporary.rename(file.path);
  } catch (_) {
    try {
      if (await temporary.exists()) await temporaryFileDelete(temporary);
    } catch (error, stackTrace) {
      // The original failure is the one the caller needs. A temporary file that
      // cannot be removed is logged here instead of replacing it.
      logCacheFailure(
        'cache temporary file not removed',
        error: error,
        stackTrace: stackTrace,
      );
    }
    rethrow;
  }
}

/// Removes a temporary sibling left by a failed [writeCacheFile]. Tests replace
/// it to make the removal fail.
Future<void> Function(File file) temporaryFileDelete = (file) async {
  await file.delete();
};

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
