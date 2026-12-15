import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'security_redaction.dart';

enum AttachmentCopiesRefusalReason {
  privateStorage,
  homeUnavailable,
  backupExclusion,
  purgeFailure,
}

class AttachmentCopiesRefusal extends FileSystemException {
  AttachmentCopiesRefusal(
    String message,
    String? path,
    this.diagnostic, {
    required this.reason,
    Iterable<String> diagnosticPaths = const [],
    OSError? osError,
  }) : diagnosticPaths = List.unmodifiable(diagnosticPaths),
       super(message, path, osError);

  final String diagnostic;
  final List<String> diagnosticPaths;
  final AttachmentCopiesRefusalReason reason;
}

class _AttachmentCopiesRootChanged extends FileSystemException {
  _AttachmentCopiesRootChanged(String path)
    : super('copies root changed during the purge', path);
}

final _attachmentPathPattern = RegExp(
  r"""(?<![:\w])(?:[A-Za-z]:[\\/]|\\\\[^\\/\s]+[\\/][^\\/\s]+[\\/]|~/|/)[^\s'"()<>]+""",
);
final _fileUriPathPattern = RegExp(r'file:/{1,3}[^\r\n]*?(?=:\d+:\d+)');
final _singleQuotedAbsolutePathPattern = RegExp(
  r"""'(?:(?:[A-Za-z]:[\\/]|\\\\|~/|/)[^']*)'""",
);
final _doubleQuotedAbsolutePathPattern = RegExp(
  r'"(?:[A-Za-z]:[\\/]|\\\\|~/|/)[^"]*"',
);

String _attachmentCopiesDiagnostic(
  Object? value, {
  Iterable<String> paths = const [],
}) {
  var diagnostic = redactDiagnostic(value);
  final orderedPaths = paths.where((path) => path.isNotEmpty).toSet().toList()
    ..sort((a, b) => b.length.compareTo(a.length));
  for (final path in orderedPaths) {
    diagnostic = diagnostic.replaceAll(path, '[PATH]');
  }
  return diagnostic
      .replaceAll(_singleQuotedAbsolutePathPattern, '[PATH]')
      .replaceAll(_doubleQuotedAbsolutePathPattern, '[PATH]')
      .replaceAll(_fileUriPathPattern, 'file:[PATH]')
      .replaceAll(_attachmentPathPattern, '[PATH]');
}

/// Redacts a diagnostic from an attachment copy failure, including known paths.
String attachmentCopiesDiagnostic(
  Object? value, {
  Iterable<String> paths = const [],
}) => _attachmentCopiesDiagnostic(value, paths: paths);

String _cleanupDiagnostic(Object error) {
  final diagnostic = switch (error) {
    AttachmentCopiesRefusal(:final diagnostic) => diagnostic,
    _ => error,
  };
  final paths = <String>{
    if (error is AttachmentCopiesRefusal) ...error.diagnosticPaths,
    if (error is FileSystemException &&
        error.path != null &&
        error.path!.isNotEmpty)
      error.path!,
  };
  return _attachmentCopiesDiagnostic(diagnostic, paths: paths);
}

final attachmentCopiesProvider = Provider<AttachmentCopies>(
  (ref) => AttachmentCopies(),
);

/// Removes the copies of earlier runs; call once at launch. The returned future
/// completes when the purge has finished. A failure is logged, and
/// [AttachmentCopies.prepare] refuses new copies until it is fixed, so the owner
/// sees it when they open an attachment.
Future<void> purgeStaleCopiesAtLaunch(ProviderContainer container) {
  return container.read(attachmentCopiesProvider).purgeStale().catchError((
    Object e,
  ) {
    debugPrint('attachment copies purge failed: ${_cleanupDiagnostic(e)}');
  });
}

/// Owner-only copies of card attachments, handed to the platform's default app.
///
/// Each app run gets its own `700` directory under the application support
/// directory (the caches directory on macOS), not the temp dir: on Linux the temp dir is the shared `/tmp`,
/// where other local users can read or pre-create the path. Each copy is `600`
/// on Linux and macOS; other platforms keep their sandbox permissions.
///
/// When the support directory is not private (see [_isPrivate]), copies go to a
/// fallback directory under the home directory instead. Every copies root this
/// user owns is purged, so a launch that picks a different directory still
/// removes what an earlier launch left behind, even in a directory that has
/// since become shared.
///
/// A run holds an exclusive lock on the `.lock` file in its directory for as
/// long as it is alive. The run is published with an empty `.ready` marker only
/// after that lock is held, so [purgeStale] never sees an unlocked run. It
/// removes only published runs whose lock is free, so a second instance never
/// deletes copies a running instance may still be reading. Copies are not
/// deleted after opening, because the default app may still be reading them.
class AttachmentCopies {
  AttachmentCopies() : this.forTesting();

  /// Takes every seam the tests replace. The public constructor takes none, so
  /// a check turned off in a test is always visible at the call site.
  @visibleForTesting
  AttachmentCopies.forTesting({
    Future<Directory> Function()? supportDirectory,
    bool Function()? usesPosixModes,
    Future<ProcessResult> Function(String, List<String>)? runProcess,
    Future<void> Function(RandomAccessFile lock)? lockExclusive,
    Future<void> Function(RandomAccessFile lock)? closeLock,
    Future<Directory> Function()? temporaryDirectory,
    Future<void> Function(FileSystemEntity entry)? deleteEntry,
    Future<void> Function(Directory directory)? excludeFromBackup,
    Future<Directory> Function(Directory support)? fallbackSupportDirectory,
    String? Function()? homeDirectory,
    Future<int> Function(String path)? ownerUid,
    Future<int> Function()? currentUid,
  }) : _supportDirectory = supportDirectory ?? _defaultBaseDirectory,
       _excludeFromBackup = excludeFromBackup ?? _excludeIosFromBackup,
       _fallbackSupportDirectory =
           fallbackSupportDirectory ??
           ((support) => _homeCacheDirectory(
             support,
             (homeDirectory ?? _environmentHome)(),
           )),
       _usesPosixModes =
           usesPosixModes ?? (() => Platform.isLinux || Platform.isMacOS),
       _runProcess = runProcess ?? Process.run,
       _lockExclusive =
           lockExclusive ?? ((lock) => lock.lock(FileLock.exclusive)),
       _closeLock = closeLock ?? ((lock) => lock.close()),
       _temporaryDirectory = temporaryDirectory ?? getTemporaryDirectory,
       _deleteEntry =
           deleteEntry ??
           ((entry) => entry.delete(recursive: entry is Directory)),
       _ownerUid = ownerUid ?? _defaultOwnerUid,
       _currentUid = currentUid ?? _defaultCurrentUid;

  static const _lockName = '.lock';
  static const _readyName = '.ready';
  static const _purgeLockName = '.attachment_purge.lock';

  /// The copies root inside a base directory: `<base>/opened_attachments`.
  static const _rootName = 'opened_attachments';

  /// The group-write mode bit (S_IWGRP, 0o020). A group member can create
  /// entries in a group-writable directory just as another user can in a
  /// world-writable one.
  static const _groupWrite = 0x10;

  /// The other-write mode bit (S_IWOTH, 0o002).
  static const _otherWrite = 0x2;

  /// The group and other permission bits (0o077): any set means the directory
  /// is not owner-only.
  static const _groupOrOtherBits = 0x3f;

  /// Name prefix of a run that a purge renamed before deleting it. Such a
  /// directory is removed by the next purge that finds it.
  static const _removingPrefix = 'removing-';

  /// The names runs get: `run-<token>`, and `removing-run-<token>` once a purge
  /// has renamed one. Nothing else under the copies root is touched by a purge.
  static final _runName = RegExp(r'^run-[0-9a-f]{32}$');
  static final _removingRunName = RegExp(r'^removing-run-[0-9a-f]{32}$');

  /// How long an unpublished run must go unchanged before a purge removes it.
  static const _unpublishedRunAge = Duration(days: 1);

  /// The native handler that sets the backup attribute on a directory. The
  /// envelope cache uses the same handler, which accepts any directory.
  static const _backupChannel = MethodChannel(
    'app.planka/envelope_cache_backup',
  );

  /// Names of copies that earlier versions wrote to the temp directory:
  /// `planka-<id>-<name>`. Planka ids are numeric, so other `planka-` files,
  /// such as a log, do not match.
  static final _legacyCopy = RegExp(r'^planka-\d+-');

  /// Locks of runs alive in this process. Advisory file locks belong to the
  /// process, so a purge in the same process must check this set itself.
  static final Map<String, RandomAccessFile> _liveRuns = {};

  /// Completes when the last purge started in this process has finished. Purges
  /// queue behind it, because a file lock does not exclude a second purge in the
  /// same process.
  static Future<void> _purgeQueue = Future<void>.value();

  final Future<Directory> Function() _supportDirectory;
  final Future<Directory> Function(Directory support) _fallbackSupportDirectory;
  final bool Function() _usesPosixModes;
  final Future<ProcessResult> Function(String, List<String>) _runProcess;
  final Future<void> Function(RandomAccessFile lock) _lockExclusive;
  final Future<void> Function(RandomAccessFile lock) _closeLock;
  final Future<Directory> Function() _temporaryDirectory;
  final Future<void> Function(FileSystemEntity entry) _deleteEntry;
  final Future<void> Function(Directory directory) _excludeFromBackup;
  final Future<int> Function(String path) _ownerUid;
  final Future<int> Function() _currentUid;

  Future<Directory>? _run;
  Future<void>? _legacyScan;
  Future<void>? _staleScan;
  int _opened = 0;
  Future<int>? _myUid;
  String? _validatedPrivateRunPath;

  /// Every error and stack trace that stopped a purge, in order.
  final List<({Object error, StackTrace stackTrace})> _purgeErrors = [];

  /// The copies root under [base], a canonical private directory. The root
  /// itself must not be a link and must be private.
  Future<Directory> _rootIn(Directory base) async {
    final root = Directory(p.join(base.path, _rootName));
    if (_usesPosixModes()) {
      // This app never creates a link here. Following one could send copies to
      // a shared directory after the base was checked, so it is refused.
      if (await FileSystemEntity.isLink(root.path)) {
        throw FileSystemException('copies root is a symbolic link', root.path);
      }
      final sharedPath = await _privateFailurePath(root.path);
      if (sharedPath != null) {
        throw FileSystemException(
          'copies root is not private: $sharedPath',
          sharedPath,
        );
      }
    }
    return root;
  }

  /// The canonical directories copies may have been written under, in the order
  /// they are tried: the support directory, then the fallback. Each is resolved,
  /// so later operations never go through a link in a shared parent.
  ///
  /// A fallback that cannot be computed (HOME is unset) is returned as
  /// [fallbackError], not dropped. It may hide copies an earlier launch left
  /// there, so the purge fails with it, and [prepare] refuses until HOME is set,
  /// even when the support directory is private. Copy creation also names it
  /// when no private directory is left.
  Future<({List<Directory> bases, FileSystemException? fallbackError})>
  _candidateBases() async {
    final support = await _supportDirectory();
    if (!_usesPosixModes()) return (bases: [support], fallbackError: null);
    final primary = Directory(await _resolvedPath(support.path));
    final bases = [primary];
    FileSystemException? fallbackError;
    try {
      final fallback = await _fallbackSupportDirectory(support);
      final resolved = await _resolvedPath(fallback.path);
      if (resolved != primary.path) bases.add(Directory(resolved));
    } on FileSystemException catch (e) {
      fallbackError = e;
    }
    return (bases: bases, fallbackError: fallbackError);
  }

  /// The candidates that are private now. Copies are only created under these,
  /// the first one first.
  Future<List<Directory>> _requirePrivateBases() async {
    final candidates = await _candidateBases();
    final bases = <Directory>[];
    final rejectedPaths = <String>[];
    for (var index = 0; index < candidates.bases.length; index++) {
      final base = candidates.bases[index];
      final issuePath = _usesPosixModes()
          ? await _privateFailurePath(base.path)
          : null;
      if (issuePath == null) {
        bases.add(base);
      } else {
        rejectedPaths.add(issuePath);
        if (index == 0) {
          debugPrint(
            'attachment copies support base rejected: '
            '${_attachmentCopiesDiagnostic(base.path, paths: [base.path])}; '
            'shared path: '
            '${_attachmentCopiesDiagnostic(issuePath, paths: [issuePath])}',
          );
        }
      }
    }
    if (bases.isEmpty) {
      final cause = candidates.fallbackError;
      // With a fallback failure, the cause is the thing to fix, not the support
      // folder: the message names it and carries no path to the support folder.
      if (cause != null) {
        final namedPaths = rejectedPaths
            .toSet()
            .map(redactDiagnostic)
            .join(', ');
        final location = namedPaths.isEmpty ? '' : ' at $namedPaths';
        final message =
            'The support folder is not private$location, and no fallback is '
            'available: ${cause.message}';
        throw AttachmentCopiesRefusal(
          message,
          null,
          message,
          reason: cause is AttachmentCopiesRefusal
              ? cause.reason
              : AttachmentCopiesRefusalReason.privateStorage,
          diagnosticPaths: rejectedPaths,
        );
      }
      final paths = rejectedPaths.toSet().toList();
      final namedPaths = paths.map(redactDiagnostic).join(', ');
      throw AttachmentCopiesRefusal(
        'no private directory outside shared directories: $namedPaths',
        paths.isEmpty ? null : paths.first,
        'no private directory outside shared directories: $namedPaths',
        reason: AttachmentCopiesRefusalReason.privateStorage,
        diagnosticPaths: paths,
      );
    }
    if (bases.first.path != candidates.bases.first.path) {
      debugPrint(
        'attachment copies fallback base selected: '
        '${_attachmentCopiesDiagnostic(bases.first.path, paths: [bases.first.path])}',
      );
    }
    return bases;
  }

  /// The canonical directory copies are created under: the first private base.
  Future<Directory> _baseDirectory() async =>
      (await _requirePrivateBases()).first;

  /// Whether [path], with symbolic links resolved, is outside `/tmp` and no
  /// directory on its path is writable by other users, their group, or a user
  /// other than the owner and root. The temp directory itself is shared unless
  /// it is owner-only, as the per-user temp directory on macOS is.
  /// The first path that makes [path] unsafe, or null when it is private.
  Future<String?> _privateFailurePath(String path) async {
    final resolved = await _resolvedPath(path);
    if (await _isInAny(resolved, ['/tmp'])) return await _resolvedPath('/tmp');
    final temp = await _resolvedPath((await _temporaryDirectory()).path);
    if (p.equals(resolved, temp) || p.isWithin(temp, resolved)) {
      if (!await _isOwnerOnly(temp)) return temp;
    }
    return _otherWritableAncestor(resolved);
  }

  /// Whether [path] or one of its ancestors is writable by other users or their
  /// group, or is owned by a user who is neither this user nor root. The owner
  /// is checked whatever the mode: an owner can restore write access to a
  /// read-only directory at any time. The sticky bit does not help: anyone can
  /// still create an entry in a sticky directory such as /var/tmp, so a path
  /// under it can be pre-created.
  Future<String?> _otherWritableAncestor(String path) async {
    var dir = p.normalize(path);
    while (true) {
      final stat = await FileStat.stat(dir);
      if (stat.type != FileSystemEntityType.notFound) {
        if ((stat.mode & (_otherWrite | _groupWrite)) != 0) return dir;
        if (!await _isTrustedOwner(dir)) return dir;
      }
      final parent = p.dirname(dir);
      if (parent == dir) return null;
      dir = parent;
    }
  }

  /// Whether [path] is a directory with no group or other permission bits and
  /// owned by this user.
  Future<bool> _isOwnerOnly(String path) async {
    final stat = await FileStat.stat(path);
    if (stat.type == FileSystemEntityType.notFound) return false;
    if ((stat.mode & _groupOrOtherBits) != 0) return false;
    return _isOwnedByUser(path);
  }

  Future<void> _verifyPosixMode(
    String path,
    String expectedMode,
    FileSystemEntityType expectedType,
    String description, {
    bool requireOwner = false,
  }) async {
    if (!_usesPosixModes()) return;
    if (await _typeOf(path) != expectedType) {
      throw FileSystemException(
        '$description is not the expected file type',
        path,
      );
    }
    final actualMode = (await FileStat.stat(path)).mode & 0x1ff;
    final expected = int.parse(expectedMode, radix: 8);
    if (actualMode != expected) {
      throw FileSystemException(
        '$description mode is ${actualMode.toRadixString(8)}, '
        'expected $expectedMode',
        path,
      );
    }
    if (requireOwner && !await _isOwnedByUser(path)) {
      throw FileSystemException('$description is not owned by this user', path);
    }
  }

  /// Whether [path] is owned by this user. A failed lookup throws, so it is never
  /// read as "not owned".
  Future<bool> _isOwnedByUser(String path) async =>
      await _ownerUid(path) == await _uid();

  /// Runs [check] on [path]. A failure after [path] has been removed, such as an
  /// entry another process deleted since it was listed, gives null, so the
  /// caller skips it. A failure while [path] still exists is rethrown, so a
  /// lookup error is never read as "gone".
  Future<T?> _unlessGone<T>(String path, Future<T> Function() check) async {
    try {
      return await check();
    } on FileSystemException {
      if (await _typeOf(path) == FileSystemEntityType.notFound) return null;
      rethrow;
    }
  }

  /// Whether [path] is owned by this user or by root.
  Future<bool> _isTrustedOwner(String path) async {
    final owner = await _ownerUid(path);
    return owner == 0 || owner == await _uid();
  }

  /// This process's user id, read once per instance.
  Future<int> _uid() => _myUid ??= _currentUid();

  /// Whether [path], with symbolic links resolved, is one of [dirs] or inside
  /// one of them.
  static Future<bool> _isInAny(String path, Iterable<String> dirs) async {
    final resolved = await _resolvedPath(path);
    for (final dir in dirs) {
      final root = await _resolvedPath(dir);
      if (p.equals(resolved, root) || p.isWithin(root, resolved)) return true;
    }
    return false;
  }

  /// [path] with its symbolic links resolved. A path that does not exist yet is
  /// resolved through its nearest existing ancestor.
  static Future<String> _resolvedPath(String path) async {
    var existing = p.normalize(path);
    final missing = <String>[];
    while (await FileSystemEntity.type(existing, followLinks: false) ==
        FileSystemEntityType.notFound) {
      final parent = p.dirname(existing);
      if (parent == existing) break;
      missing.insert(0, p.basename(existing));
      existing = parent;
    }
    final real = await Directory(existing).resolveSymbolicLinks();
    return p.joinAll([real, ...missing]);
  }

  /// Where copies go when the support directory is not private: the user's
  /// cache directory under home. It is a different directory from the XDG data
  /// directory the support directory usually is, so a support directory that
  /// is rejected is never retried.
  static Future<Directory> _homeCacheDirectory(
    Directory support,
    String? home,
  ) async {
    if (home == null || home.isEmpty) {
      // Names the variable: the support folder is not the thing to fix here.
      const message =
          'The HOME environment variable is not set, so there is no fallback '
          'directory for attachment copies';
      throw AttachmentCopiesRefusal(
        message,
        null,
        message,
        reason: AttachmentCopiesRefusalReason.homeUnavailable,
      );
    }
    return Directory(p.join(home, '.cache', p.basename(support.path)));
  }

  /// Removes the copies of every earlier run that has exited. Runs that are
  /// still alive are left alone. Call once at launch, before any attachment is
  /// opened. If a stale run cannot be removed, [prepare] refuses to create new
  /// copies for the rest of this run, so the failure is shown when the owner
  /// opens an attachment.
  ///
  /// Only this app's own run copies are removed here, so the time before the
  /// first frame does not grow with the shared temp directory. [purgeLegacy]
  /// handles that directory.
  ///
  /// Every candidate copies root this user owns is purged, including one whose
  /// directory has since become shared, so no copies outlive a launch. A root
  /// is purged under a lock file inside it, so two launches never delete the
  /// same copy at once. A launch that finds another launch's purge running
  /// waits for it: the lock is only held for that purge, and the OS frees it
  /// when the holder exits.
  Future<void> purgeRuns() => _queuePurge(() async {
    // Every candidate is tried, even after one fails. The first failure is
    // raised at the end, so no candidate is left out of this launch's cleanup.
    // A fallback that cannot be resolved is a failure too: copies it held from
    // an earlier launch cannot be seen, so they are not reported as removed.
    final candidates = await _candidateBases();
    Object? failure = candidates.fallbackError;
    StackTrace? failureStackTrace;
    for (final base in candidates.bases) {
      try {
        await _purgeRoot(base);
      } catch (e, stackTrace) {
        if (failure == null) {
          failure = e;
          failureStackTrace = stackTrace;
        } else {
          _recordPurgeFailure(e, stackTrace);
        }
      }
    }
    if (failure != null) {
      final stackTrace = failureStackTrace;
      if (stackTrace != null) Error.throwWithStackTrace(failure, stackTrace);
      throw failure;
    }
  });

  /// Purges the runs under the copies root in [base], if one exists. A root that
  /// exists must be purged, or this throws: copies that cannot be removed are a
  /// failed cleanup, and [prepare] refuses new copies until a later launch
  /// removes them. A candidate with no root has nothing to purge and is no
  /// error.
  Future<void> _purgeRoot(Directory base) async {
    // Only a missing directory is empty. A link or a file where a candidate was
    // resolved is a swap after resolution, so it fails the purge.
    final baseType = await _typeOf(base.path);
    if (baseType == FileSystemEntityType.notFound) return;
    if (baseType != FileSystemEntityType.directory) {
      throw FileSystemException(
        'copies directory is a link or a file',
        base.path,
      );
    }
    final root = Directory(p.join(base.path, _rootName));
    if (await _typeOf(root.path) == FileSystemEntityType.notFound) return;
    if (_usesPosixModes()) await _makeBasePrivate(base);
    if (await _typeOf(root.path) != FileSystemEntityType.directory) {
      throw FileSystemException('copies root is a link or a file', root.path);
    }
    if (_usesPosixModes()) {
      if (!await _isOwnedByUser(root.path)) {
        throw FileSystemException(
          'copies root is not owned by this user',
          root.path,
        );
      }
      await _restrictOwnedDirectory(root.path);
    }
    final expected = await Directory(root.path).resolveSymbolicLinks();
    await _underLock(root, () => _purgeRunsIn(root, expected));
  }

  /// Makes [base], which holds a copies root, owner-only. Every directory above
  /// [base] is checked before [base] is touched. While none of them is writable
  /// by another user, no one can swap a link into the path, so the chmod acts on
  /// [base] itself. [base] is resolved again afterwards, and a different result
  /// fails the purge.
  Future<void> _makeBasePrivate(Directory base) async {
    final sharedAncestor = await _otherWritableAncestor(p.dirname(base.path));
    if (sharedAncestor != null) {
      throw FileSystemException(
        'copies directory is under a shared directory: $sharedAncestor',
        sharedAncestor,
      );
    }
    if (!await _isOwnedByUser(base.path)) {
      throw FileSystemException(
        'copies directory is not owned by this user',
        base.path,
      );
    }
    final resolved = await Directory(base.path).resolveSymbolicLinks();
    await _restrictOwnedDirectory(base.path);
    if (await Directory(base.path).resolveSymbolicLinks() != resolved) {
      throw FileSystemException(
        'copies directory changed during its chmod',
        base.path,
      );
    }
    final sharedPath = await _privateFailurePath(base.path);
    if (sharedPath != null) {
      throw FileSystemException(
        'copies directory is shared and cannot be made private: $sharedPath',
        sharedPath,
      );
    }
  }

  /// The type of [path], without following a link.
  static Future<FileSystemEntityType> _typeOf(String path) =>
      FileSystemEntity.type(path, followLinks: false);

  /// Whether [path] is a regular file this user owns. A link is never one.
  Future<bool> _isOwnRegularFile(String path) async {
    if (await _typeOf(path) != FileSystemEntityType.file) return false;
    return !_usesPosixModes() || await _isOwnedByUser(path);
  }

  /// Makes [path], a directory this user owns, exactly owner-only. A directory
  /// another user owns is refused.
  Future<void> _restrictOwnedDirectory(String path) async {
    if (!await _isOwnedByUser(path)) {
      throw FileSystemException('directory is not owned by this user', path);
    }
    final resolved = await Directory(path).resolveSymbolicLinks();
    final mode = (await FileStat.stat(path)).mode;
    if ((mode & _groupOrOtherBits) != 0) {
      await _chmod(path, '700');
      if (await Directory(path).resolveSymbolicLinks() != resolved) {
        throw FileSystemException(
          'copies directory changed during its chmod',
          path,
        );
      }
    }
    await _verifyPosixMode(
      path,
      '700',
      FileSystemEntityType.directory,
      'copies directory',
      requireOwner: true,
    );
  }

  /// Whether everything under [dir] is a file or directory, with no link. Links
  /// are listed, never followed, and one is a reason to leave the tree alone, so
  /// a planted link can never point an operation somewhere else. The run itself
  /// is checked for ownership once, by the caller. Checking every entry would
  /// cost a process per copy, and [prepare] waits for the purge.
  Future<bool> _isOwnTree(Directory dir) async {
    await for (final entry in dir.list(recursive: true, followLinks: false)) {
      if (entry is Link) return false;
    }
    return true;
  }

  /// Throws if [root] no longer resolves to [expected], the path it had when
  /// the purge began. A root swapped for a link is refused before anything under
  /// it is touched.
  Future<void> _assertUnchanged(Directory root, String expected) async {
    if (await Directory(root.path).resolveSymbolicLinks() != expected) {
      throw _AttachmentCopiesRootChanged(root.path);
    }
  }

  /// Removes the legacy copies in the temp directory. The scan runs once per
  /// instance; [prepare] waits for it, and starts it if no caller has, so no
  /// copy is created before it finishes. If no private destination can be
  /// selected or its purge lock cannot be set up, the ownership-checked scan
  /// still runs before that failure is reported. A failed scan blocks new
  /// copies, as a failed [purgeRuns] does.
  Future<void> purgeLegacy() => _legacyScan ??= _queuePurge(() async {
    var scanStarted = false;
    Future<void> scan() {
      scanStarted = true;
      return _purgeLegacy();
    }

    try {
      final base = await _baseDirectory();
      await _underLock(base, scan);
    } catch (error, stackTrace) {
      if (scanStarted) rethrow;
      _recordPurgeFailure(error, stackTrace);
      await _purgeLegacy();
      Error.throwWithStackTrace(error, stackTrace);
    }
  });

  /// Both purges, in order: the run copies, then the legacy copies. Started
  /// once per instance; [prepare] waits for it.
  ///
  /// Both are attempted even when the first fails, so legacy copies in the shared
  /// temp directory are removed whatever happens to the run copies. Failures are
  /// recorded as they happen, and [_throwIfPurgeFailed] reports them all.
  Future<void> purgeStale() => _staleScan ??= () async {
    try {
      await purgeRuns();
    } catch (error, stackTrace) {
      _recordPurgeFailure(error, stackTrace);
    }
    try {
      await purgeLegacy();
    } catch (error, stackTrace) {
      _recordPurgeFailure(error, stackTrace);
    }
    _throwIfPurgeFailed();
  }();

  /// Queues [purge] behind any purge already running in this process. The queue
  /// always advances, even when the purge fails, and a failure blocks new copies
  /// in [prepare].
  Future<void> _queuePurge(Future<void> Function() purge) async {
    final earlier = _purgeQueue;
    final done = Completer<void>();
    _purgeQueue = done.future;
    await earlier;
    try {
      await purge();
    } catch (e, stackTrace) {
      _recordPurgeFailure(e, stackTrace);
      debugPrint(
        'attachment copies purge failed: ${_cleanupDiagnostic(e)}\n'
        '${_attachmentCopiesDiagnostic(stackTrace)}',
      );
      rethrow;
    } finally {
      done.complete();
    }
  }

  void _recordPurgeFailure(Object error, StackTrace stackTrace) {
    if (_purgeErrors.any((failure) => identical(failure.error, error))) return;
    _purgeErrors.add((error: error, stackTrace: stackTrace));
  }

  /// Creates [dir] and any missing parent. On Linux and macOS each new directory
  /// is made owner-only by mkdir, not left to the umask: under a umask of 0002 it
  /// would be group-writable, and every later privacy check would reject it. The
  /// existing ancestor must not be writable by other users, so no one can swap an
  /// entry into the new path.
  Future<void> _createDirectory(Directory dir) async {
    if (!_usesPosixModes()) {
      await dir.create(recursive: true);
      return;
    }
    final missing = <Directory>[];
    var existing = dir;
    while (await _typeOf(existing.path) == FileSystemEntityType.notFound) {
      missing.insert(0, existing);
      existing = Directory(p.dirname(existing.path));
    }
    if (missing.isEmpty) return;
    final sharedAncestor = await _otherWritableAncestor(existing.path);
    if (sharedAncestor != null) {
      throw FileSystemException(
        'copies directory is under a shared directory: $sharedAncestor',
        sharedAncestor,
      );
    }
    for (final created in missing) {
      final ProcessResult result;
      try {
        result = await _runProcess('mkdir', ['-m', '700', created.path]);
      } on ProcessException catch (e) {
        throw FileSystemException(
          'mkdir 700 failed: ${e.message}',
          created.path,
        );
      }
      if (result.exitCode == 0) {
        await _verifyPosixMode(
          created.path,
          '700',
          FileSystemEntityType.directory,
          'copies directory',
          requireOwner: true,
        );
        continue;
      }
      // Another launch may have created this component after the check above,
      // so mkdir reports it exists. That is fine only if what it made is still a
      // real directory this user owns, owner-only. Anything else is refused.
      if (await _isOwnPrivateDirectory(created.path)) continue;
      throw FileSystemException(
        'mkdir 700 failed: ${result.stderr.toString().trim()}',
        created.path,
      );
    }
  }

  /// Whether [path] is a directory, not a link, that this user owns and that no
  /// other user can reach. A lookup that fails throws.
  Future<bool> _isOwnPrivateDirectory(String path) async {
    if (await _typeOf(path) != FileSystemEntityType.directory) return false;
    if (((await FileStat.stat(path)).mode & 0x1ff) != 0x1c0) return false;
    return _isOwnedByUser(path);
  }

  /// Runs [purge] while holding the purge lock file in [dir]. A lock entry that
  /// is a link, or that this user does not own, is replaced rather than opened,
  /// so the lock never writes to a file someone else chose. A failure to close
  /// the lock is a purge failure too, and it is raised here.
  Future<void> _underLock(Directory dir, Future<void> Function() purge) async {
    await _createDirectory(dir);
    final lockPath = p.join(dir.path, _purgeLockName);
    if (await _typeOf(lockPath) != FileSystemEntityType.notFound &&
        !await _isOwnRegularFile(lockPath)) {
      // Deleting a link removes the link, not what it points to.
      await File(lockPath).delete();
    }
    // Append never truncates, so even a lock file that was a link to something
    // else could not lose its contents here.
    final lock = await File(lockPath).open(mode: FileMode.append);
    try {
      await lock.lock(FileLock.blockingExclusive);
      await purge();
    } catch (_) {
      // The purge's own error is the one to report, so a failure to close the
      // lock here is logged and must not replace it.
      try {
        await _closeLock(lock);
      } catch (closeError) {
        _logCleanupFailure(closeError);
      }
      rethrow;
    }
    // Closed on success, so a failure to close is the purge's failure.
    await _closeLock(lock);
  }

  /// Removes the runs under [root], whose resolved path is [expected]. A run that
  /// another user made, or that holds a link, or whose marker or lock is not a
  /// regular file this user owns, cannot be removed safely. Those are counted
  /// and reported after the rest are purged, so they are never left without a
  /// notice. A run still being created, or held by a live instance, is expected
  /// and is left alone. A failed check or removal is reported after the other
  /// runs are checked under this verified root lock.
  Future<void> _purgeRunsIn(Directory root, String expected) async {
    final unremovable = <String>[];
    Object? failure;
    StackTrace? failureStackTrace;
    void recordFailure(Object error, StackTrace stackTrace) {
      _recordPurgeFailure(error, stackTrace);
      failure ??= error;
      failureStackTrace ??= stackTrace;
    }

    // Listed without following links: a link is never taken for a run.
    final entries = await root.list(followLinks: false).toList();
    for (final entry in entries) {
      await _assertUnchanged(root, expected);
      try {
        // A link in the root is never followed, and it is reported, not ignored.
        if (entry is Link) {
          _logSkipped('run entry is a symbolic link', entry.path);
          unremovable.add(entry.path);
          continue;
        }
        if (entry is! Directory) continue;
        // Only names this app gives its runs are touched. An unrelated folder under
        // the copies root is left alone, whatever its age or contents.
        final name = p.basename(entry.path);
        final removing = _removingRunName.hasMatch(name);
        if (!removing && !_runName.hasMatch(name)) continue;
        // A run another user created is not ours to remove. A run that vanished
        // since the listing is skipped; a failed lookup on one still there is not.
        if (_usesPosixModes()) {
          final owned = await _unlessGone(
            entry.path,
            () => _isOwnedByUser(entry.path),
          );
          if (owned == null) continue;
          if (!owned) {
            _logSkipped('run is not owned', entry.path);
            unremovable.add(entry.path);
            continue;
          }
          final restricted = await _unlessGone(entry.path, () async {
            await _restrictOwnedDirectory(entry.path);
            return true;
          });
          if (restricted == null) continue;
        }
        // A run renamed by an earlier purge, whose delete was cut short. It was
        // unlocked when it was renamed, and nothing else is created under this
        // name, so it is removed as it is.
        if (removing) {
          if (await _isOwnTree(entry)) {
            await _deleteRun(entry);
          } else {
            _logSkipped('run is not owned or contains a link', entry.path);
            unremovable.add(entry.path);
          }
          continue;
        }
        // Checked before the live set: a run registers itself in that set before
        // it is published, so a published run is always in one of them. No marker
        // means the run is being created now, or a launch stopped before it could
        // publish it. Creating a run takes moments, so a run unchanged for a day
        // is the second case: it is removed rather than left to pile up.
        final readyPath = p.join(entry.path, _readyName);
        if (await _typeOf(readyPath) == FileSystemEntityType.notFound) {
          // A run that vanished since the listing is not an old run, so it is
          // skipped; a run that is old but holds a link is reported.
          if (await entry.exists() &&
              await _unchangedFor(entry.path, _unpublishedRunAge)) {
            if (await _isOwnTree(entry)) {
              await _removeRun(entry, root, expected);
            } else {
              _logSkipped('run is not owned or contains a link', entry.path);
              unremovable.add(entry.path);
            }
          }
          continue;
        }
        if (!await _isOwnRegularFile(readyPath)) {
          _logSkipped('run marker is not owned', entry.path);
          unremovable.add(entry.path);
          continue;
        }
        if (_liveRuns.containsKey(entry.path)) continue;
        if (!await _isOwnRegularFile(p.join(entry.path, _lockName))) {
          _logSkipped('run lock is not owned', entry.path);
          unremovable.add(entry.path);
          continue;
        }
        if (!await _isOwnTree(entry)) {
          _logSkipped('run is not owned or contains a link', entry.path);
          unremovable.add(entry.path);
          continue;
        }
        final lock = await File(
          p.join(entry.path, _lockName),
        ).open(mode: FileMode.append);
        try {
          await _lockExclusive(lock);
        } catch (e) {
          try {
            await _closeLock(lock);
          } catch (closeError) {
            _logCleanupFailure(closeError);
          }
          // Another running instance holds the lock, so its copies stay. Other
          // lock errors leave this run untouched and are reported after the
          // remaining runs are checked.
          if (e is FileSystemException && _isLockContention(e)) {
            _logSkipped('run is still locked', entry.path);
            continue;
          }
          rethrow;
        }
        await lock.close();
        if (!await entry.exists()) continue;
        await _removeRun(entry, root, expected);
      } on _AttachmentCopiesRootChanged {
        rethrow;
      } catch (error, stackTrace) {
        await _assertUnchanged(root, expected);
        if (error is FileSystemException) {
          final failedPath = error.path == null || error.path!.isEmpty
              ? entry.path
              : error.path!;
          if (await _typeOf(failedPath) == FileSystemEntityType.notFound) {
            continue;
          }
        }
        recordFailure(error, stackTrace);
      }
    }
    await _assertUnchanged(root, expected);
    if (unremovable.isNotEmpty) {
      recordFailure(
        FileSystemException(
          'runs could not be removed: not owned by this user, or holding a link '
          '(${unremovable.join(', ')})',
          root.path,
        ),
        StackTrace.current,
      );
    }
    if (failure != null) {
      Error.throwWithStackTrace(failure!, failureStackTrace!);
    }
  }

  /// Removes the run at [entry], which is under [root] (resolved to [expected]).
  /// It is renamed out of the way before any file is removed, so a recursive
  /// delete that stops part way cannot leave the marker behind.
  Future<void> _removeRun(
    Directory entry,
    Directory root,
    String expected,
  ) async {
    await _assertUnchanged(root, expected);
    // The run is renamed before any file is removed. A recursive delete can
    // stop part way and remove the marker first; the `removing-` name is kept
    // by the next purge instead, so the rest of the run is never skipped.
    final removing = Directory(
      p.join(root.path, '$_removingPrefix${p.basename(entry.path)}'),
    );
    try {
      await entry.rename(removing.path);
    } on FileSystemException catch (e) {
      // The default app still has a copy open. It is removed at a later launch.
      if (_isSharingViolation(e)) {
        _logSkipped('run is still open', entry.path);
        return;
      }
      rethrow;
    }
    await _deleteRun(removing);
  }

  /// Whether [path] has not changed for at least [age]. Creating or removing an
  /// entry in a directory changes its modification time.
  static Future<bool> _unchangedFor(String path, Duration age) async {
    final stat = await FileStat.stat(path);
    // A missing path reports the epoch as its time, so it is not old: it is gone.
    if (stat.type == FileSystemEntityType.notFound) return false;
    return DateTime.now().difference(stat.modified) >= age;
  }

  /// Deletes a run directory. Copies the default app still has open are left
  /// for a later launch.
  Future<void> _deleteRun(Directory run) async {
    try {
      await _deleteEntry(run);
    } on FileSystemException catch (e) {
      if (_isSharingViolation(e)) {
        _logSkipped('run is still open', run.path);
        return;
      }
      rethrow;
    }
  }

  /// Removes copies that earlier versions wrote to the temp directory, which on
  /// Linux is the shared `/tmp`. Only regular files with the legacy name are
  /// touched, never an update APK, and links are never followed. Files another
  /// user owns and copies another app still has open are skipped. A failed
  /// directory listing or removal of this user's own copy refuses new copies.
  Future<void> _purgeLegacy() async {
    final temp = await _temporaryDirectory();
    if (!await temp.exists()) return;
    Object? failure;
    StackTrace? failureStackTrace;
    await for (final entry in temp.list(followLinks: false)) {
      if (entry is! File) continue;
      final name = p.basename(entry.path);
      if (!_legacyCopy.hasMatch(name)) continue;
      // Unlinking needs write access to the directory, not ownership of the file.
      // A shared temp dir without the sticky bit lets this user delete another
      // user's copy, so ownership is checked before anything is removed.
      try {
        if (_usesPosixModes()) {
          final owned = await _unlessGone(
            entry.path,
            () => _isOwnRegularFile(entry.path),
          );
          if (owned == null) continue;
          if (!owned) {
            _logSkipped('legacy copy is not owned', entry.path);
            continue;
          }
        }
        await _deleteEntry(entry);
      } catch (error, stackTrace) {
        if (error is FileSystemException) {
          if (await _typeOf(entry.path) == FileSystemEntityType.notFound) {
            continue;
          }
          if (_isSharingViolation(error)) {
            _logSkipped(
              'legacy copy is still open',
              entry.path,
              includePath: false,
            );
            continue;
          }
        }
        if (failure == null) {
          failure = error;
          failureStackTrace = stackTrace;
        } else {
          _recordPurgeFailure(error, stackTrace);
        }
      }
    }
    if (failure != null) {
      Error.throwWithStackTrace(failure, failureStackTrace!);
    }
  }

  static void _logSkipped(
    String reason,
    String path, {
    bool includePath = true,
  }) {
    final location = includePath
        ? ': ${_attachmentCopiesDiagnostic(path, paths: [path])}'
        : '';
    debugPrint('attachment copies purge skipped $reason$location');
  }

  /// Whether [e] is a sharing violation from deleting a file or run directory
  /// that another process still has open, such as a copy the default app is
  /// showing. Errno 32 is ERROR_SHARING_VIOLATION on Windows; on POSIX it is
  /// EPIPE, which unlink and rmdir never return, so no platform check is needed.
  static bool _isSharingViolation(FileSystemException e) =>
      e.osError?.errorCode == 32;

  /// Whether [e] is a non-blocking lock that another process holds. The errno
  /// differs by platform: EAGAIN/EWOULDBLOCK on POSIX and
  /// ERROR_LOCK_VIOLATION on Windows.
  static bool _isLockContention(FileSystemException e) {
    final code = e.osError?.errorCode;
    if (Platform.isWindows) return code == 33;
    final eagain = Platform.isMacOS || Platform.isIOS ? 35 : 11;
    return code == eagain;
  }

  /// Ends this run's hold on its copies, so a later purge may remove them. The
  /// process does the same on exit.
  @visibleForTesting
  Future<void> close() async {
    final run = _run;
    _run = null;
    if (run == null) return;
    final path = (await run).path;
    final lock = _liveRuns.remove(path);
    await lock?.close();
  }

  /// Returns a path for a new copy of attachment [id] named [name], inside its
  /// own directory in this run, with the file at `600` on Linux and macOS.
  /// Throws if the modes cannot be set, so nothing is downloaded into a
  /// readable file.
  Future<String> prepare(String id, String name) async {
    _throwIfPurgeFailed();
    // Earlier copies are removed before this launch creates its first copy. A
    // failed scan adds to _purgeErrors, which the check below reports.
    await purgeStale();
    final run = await _runDir();
    await _validateRunDirectory(run);
    // Each open gets a new directory, so reopening an attachment never
    // truncates a copy that a viewer from an earlier open may still be reading.
    final copyDir = Directory(p.join(run.path, 'open-${_opened++}'));
    await copyDir.create();
    try {
      await _chmod(copyDir.path, '700');
      await _verifyPosixMode(
        copyDir.path,
        '700',
        FileSystemEntityType.directory,
        'attachment copy directory',
        requireOwner: true,
      );
      // Attachment ids and names are user-supplied; strip path separators so
      // they can't escape the copy directory.
      final safeId = _oneComponent(id);
      final safeName = _oneComponent(name);
      final path = p.join(copyDir.path, 'planka-$safeId-$safeName');
      if (!p.isWithin(copyDir.path, path)) {
        throw FileSystemException('copy would leave its directory', path);
      }
      await File(path).create(exclusive: true);
      await _chmod(path, '600');
      await _verifyPosixMode(
        path,
        '600',
        FileSystemEntityType.file,
        'attachment copy file',
        requireOwner: true,
      );
      return path;
    } catch (error, stackTrace) {
      try {
        await _deleteEntry(copyDir);
      } catch (deleteError) {
        _logCleanupFailure(deleteError);
      }
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  Future<void> _validateRunDirectory(Directory run) async {
    if (await _typeOf(run.path) != FileSystemEntityType.directory) {
      throw FileSystemException(
        'cached copies run is not a directory',
        run.path,
      );
    }
    if (!_usesPosixModes()) return;
    if (!p.equals(await _resolvedPath(run.path), run.path)) {
      throw FileSystemException('cached copies run changed location', run.path);
    }
    final alreadyValidated = _validatedPrivateRunPath == run.path;
    if (!alreadyValidated) {
      // Another user cannot change ownership or replace these validated
      // ancestors. The run's type, location, and modes are still checked below.
      final sharedPath = await _privateFailurePath(run.path);
      if (sharedPath != null) {
        throw FileSystemException(
          'cached copies run is under a shared directory: $sharedPath',
          sharedPath,
        );
      }
    }
    await _verifyPosixMode(
      p.dirname(run.path),
      '700',
      FileSystemEntityType.directory,
      'copies root',
      requireOwner: !alreadyValidated,
    );
    await _verifyPosixMode(
      run.path,
      '700',
      FileSystemEntityType.directory,
      'copies run directory',
      requireOwner: !alreadyValidated,
    );
    _validatedPrivateRunPath = run.path;
  }

  void _throwIfPurgeFailed() {
    if (_purgeErrors.isEmpty) return;
    // Each cause is named once, however many times it was recorded.
    final causes = _purgeErrors
        .map((failure) {
          final error = failure.error;
          var message = error is FileSystemException ? error.message : '$error';
          final paths = <String>{
            if (error is FileSystemException &&
                error.path != null &&
                error.path!.isNotEmpty)
              error.path!,
            if (error is AttachmentCopiesRefusal) ...error.diagnosticPaths,
          };
          if (error is FileSystemException &&
              error.path != null &&
              error.path!.isNotEmpty &&
              !message.contains(error.path!)) {
            message = '$message: ${error.path}';
          }
          return _attachmentCopiesDiagnostic(message, paths: paths);
        })
        .toSet()
        .join('; ');
    final failures = _purgeErrors
        .map((failure) => failure.error)
        .whereType<FileSystemException>()
        .toList();
    // FileSystemException defaults its path to '', which is no path at all.
    final paths = {
      for (final e in failures)
        if (e.path != null && e.path!.isNotEmpty) e.path!,
    };
    // A cause that is still there is found again on every launch, so the
    // message names what to fix rather than promising a retry. Without a path,
    // the cause in the message is the thing to fix.
    final fix = paths.isEmpty
        ? 'the cause above is fixed'
        : '${paths.join(', ')} is fixed';
    throw AttachmentCopiesRefusal(
      'Attachment copies could not be removed ($causes). Opening attachments '
          'stays unavailable until $fix and the app is restarted.',
      paths.isEmpty ? null : paths.first,
      'Attachment copies could not be removed ($causes).',
      reason: AttachmentCopiesRefusalReason.purgeFailure,
      diagnosticPaths: paths,
      osError: failures.firstOrNull?.osError,
    );
  }

  static String _oneComponent(String s) => s.replaceAll(RegExp(r'[/\\]'), '_');

  Future<Directory> _runDir() {
    return _run ??= _createRun().catchError((Object e, StackTrace stackTrace) {
      _run = null;
      Error.throwWithStackTrace(e, stackTrace);
    });
  }

  Future<Directory> _createRun() async {
    // The base is canonical and private, so no other user can swap a link into
    // the copies root once it is checked.
    final root = await _rootIn(await _baseDirectory());
    await root.create(recursive: true);
    // Before any copy exists. A failure refuses the copy: on iOS the support
    // directory is backed up, and a copy must not reach a backup.
    await _excludeFromBackup(root);
    await _chmod(root.path, '700');
    await _verifyPosixMode(
      root.path,
      '700',
      FileSystemEntityType.directory,
      'copies root',
      requireOwner: true,
    );
    final random = Random.secure();
    final token = List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    final run = Directory(p.join(root.path, 'run-$token'));
    await run.create();
    RandomAccessFile? lock;
    try {
      await _chmod(run.path, '700');
      await _verifyPosixMode(
        run.path,
        '700',
        FileSystemEntityType.directory,
        'copies run directory',
        requireOwner: true,
      );
      final lockFile = File(p.join(run.path, _lockName));
      await lockFile.create();
      await _chmod(lockFile.path, '600');
      await _verifyPosixMode(
        lockFile.path,
        '600',
        FileSystemEntityType.file,
        'copies lock file',
        requireOwner: true,
      );
      lock = await lockFile.open(mode: FileMode.append);
      await _lockExclusive(lock);
      _liveRuns[run.path] = lock;
      // Published last, once the lock is held: purgeStale skips the run until
      // this marker exists.
      await File(p.join(run.path, _readyName)).create();
    } catch (_) {
      // An unpublished run is not immediately eligible for purge, so a failed
      // launch must not leave one behind. Remove it here before raising.
      _liveRuns.remove(run.path);
      try {
        if (lock != null) await _closeLock(lock);
      } catch (closeError) {
        _logCleanupFailure(closeError);
      }
      try {
        await _deleteEntry(run);
      } catch (deleteError) {
        // The original error is the one to raise. A leftover unpublished run is
        // also named in the log; a later purge removes it once it is a day old.
        _logCleanupFailure(deleteError);
      }
      rethrow;
    }
    return run;
  }

  /// Where the copies live. Time Machine backs up Application Support on macOS,
  /// but not the caches directory, so macOS uses that. Linux and iOS keep the
  /// application support directory; iOS excludes its copies root from backup.
  static Future<Directory> _defaultBaseDirectory() => Platform.isMacOS
      ? getApplicationCacheDirectory()
      : getApplicationSupportDirectory();

  /// iOS backs up the application support directory, so the copies root is
  /// excluded. Other platforms have no such attribute here.
  static Future<void> _excludeIosFromBackup(Directory directory) async {
    if (defaultTargetPlatform != TargetPlatform.iOS) return;
    try {
      await _backupChannel.invokeMethod<void>(
        'excludeFromBackup',
        directory.path,
      );
    } on PlatformException catch (e) {
      throw _backupExclusionFailure(directory, e);
    } on MissingPluginException catch (e) {
      throw _backupExclusionFailure(directory, e);
    }
  }

  static FileSystemException _backupExclusionFailure(
    Directory directory,
    Object error,
  ) {
    // The owner sees this message, so it names the step, not the raw error.
    const message =
        'Attachment copies could not be excluded from backup, so the attachment '
        'was not opened';
    debugPrint(
      'attachment copies backup exclusion failed: '
      '${_attachmentCopiesDiagnostic(error, paths: [directory.path])}',
    );
    return AttachmentCopiesRefusal(
      message,
      directory.path,
      'Attachment copies could not be excluded from backup',
      reason: AttachmentCopiesRefusalReason.backupExclusion,
      diagnosticPaths: [directory.path],
    );
  }

  /// The owner of [path] by its numeric user id. Dart's FileStat has no owner, so
  /// `stat` reports it. A failed lookup throws with its exit code and stderr.
  static Future<int> _defaultOwnerUid(String path) async {
    final ProcessResult result;
    try {
      result = await Process.run(
        'stat',
        Platform.isMacOS ? ['-f', '%u', path] : ['-c', '%u', path],
      );
    } on ProcessException catch (e) {
      throw FileSystemException('could not read the owner: ${e.message}', path);
    }
    final uid = result.exitCode == 0
        ? int.tryParse(result.stdout.toString().trim())
        : null;
    if (uid == null) {
      throw FileSystemException(
        'could not read the owner (exit ${result.exitCode}): '
        '${result.stderr.toString().trim()}',
        path,
      );
    }
    return uid;
  }

  /// The numeric user id this process runs as. A failed lookup throws with its
  /// exit code and stderr.
  static Future<int> _defaultCurrentUid() async {
    final ProcessResult result;
    try {
      result = await Process.run('id', ['-u']);
    } on ProcessException catch (e) {
      throw FileSystemException('could not read this user id: ${e.message}');
    }
    final uid = result.exitCode == 0
        ? int.tryParse(result.stdout.toString().trim())
        : null;
    if (uid == null) {
      throw FileSystemException(
        'could not read this user id (exit ${result.exitCode}): '
        '${result.stderr.toString().trim()}',
      );
    }
    return uid;
  }

  /// The HOME variable of this process, or null when it is not set.
  static String? _environmentHome() => Platform.environment['HOME'];

  /// Logs a cleanup step that failed while another error is being raised. The
  /// raised error is the one that matters, so this never replaces it.
  static void _logCleanupFailure(Object error) {
    debugPrint(
      'attachment copies cleanup failed: '
      '${_cleanupDiagnostic(error)}',
    );
  }

  // Dart's stdlib has no chmod. Unlike the best-effort restrict in
  // FileKeyValueStore, a failure here must stop the download. Only Linux and
  // macOS have POSIX modes that apply here; Windows uses ACLs, and iOS and
  // Android keep copies in the app sandbox, where launching chmod is not
  // allowed.
  Future<void> _chmod(String path, String mode) async {
    if (!_usesPosixModes()) return;
    final ProcessResult result;
    try {
      result = await _runProcess('chmod', [mode, path]);
    } on ProcessException catch (e) {
      throw FileSystemException('chmod $mode failed: ${e.message}', path);
    }
    if (result.exitCode != 0) {
      throw FileSystemException(
        'chmod $mode failed: ${result.stderr.toString().trim()}',
        path,
      );
    }
  }
}
