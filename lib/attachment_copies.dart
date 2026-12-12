import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

final attachmentCopiesProvider = Provider<AttachmentCopies>(
  (ref) => AttachmentCopies(),
);

/// Owner-only copies of card attachments, handed to the platform's default app.
///
/// Each app run gets its own `700` directory under the application support
/// directory, not the temp dir: on Linux the temp dir is the shared `/tmp`,
/// where other local users can read or pre-create the path. Each copy is `600`
/// on Linux and macOS; other platforms keep their sandbox permissions.
///
/// A run holds an exclusive lock on the `.lock` file in its directory for as
/// long as it is alive. The run is published with an empty `.ready` marker only
/// after that lock is held, so [purgeStale] never sees an unlocked run. It
/// removes only published runs whose lock is free, so a second instance never
/// deletes copies a running instance may still be reading. Copies are not
/// deleted after opening, because the default app may still be reading them.
class AttachmentCopies {
  AttachmentCopies({
    Future<Directory> Function()? supportDirectory,
    bool Function()? usesPosixModes,
    Future<ProcessResult> Function(String, List<String>)? runProcess,
    Future<void> Function(RandomAccessFile lock)? lockExclusive,
    Future<Directory> Function()? temporaryDirectory,
    Future<void> Function(FileSystemEntity entry)? deleteEntry,
  }) : _supportDirectory = supportDirectory ?? getApplicationSupportDirectory,
       _usesPosixModes =
           usesPosixModes ?? (() => Platform.isLinux || Platform.isMacOS),
       _runProcess = runProcess ?? Process.run,
       _lockExclusive =
           lockExclusive ?? ((lock) => lock.lock(FileLock.exclusive)),
       _temporaryDirectory = temporaryDirectory ?? getTemporaryDirectory,
       _deleteEntry = deleteEntry ?? ((entry) => entry.delete(recursive: true));

  static const _lockName = '.lock';
  static const _readyName = '.ready';
  static const _purgeLockName = '.attachment_purge.lock';

  /// Marker in the support directory, written when a legacy scan finishes with
  /// nothing left to retry. Its modification time is the end of that scan.
  static const _legacyDoneName = '.legacy_purged';

  /// How long a finished legacy scan is trusted. An older build that is still
  /// running can write a copy after a scan, so the scan repeats once the marker
  /// is this old: such a copy is removed within about a day, not never.
  static const _legacyScanInterval = Duration(hours: 24);

  /// Name prefix of copies that earlier versions wrote to the temp directory.
  static const _legacyPrefix = 'planka-';

  /// Update APKs that downloadUpdate writes to the temp directory as
  /// `planka-<version>.apk`. They are not copies, and a pending install needs
  /// them, so the legacy purge leaves them alone.
  static final _updateApk = RegExp(r'^planka-\d+(\.\d+)*\.apk$');

  /// Locks of runs alive in this process. Advisory file locks belong to the
  /// process, so a purge in the same process must check this set itself.
  static final Map<String, RandomAccessFile> _liveRuns = {};

  /// Completes when the last purge started in this process has finished. Purges
  /// queue behind it, because a file lock does not exclude a second purge in the
  /// same process.
  static Future<void> _purgeQueue = Future<void>.value();

  final Future<Directory> Function() _supportDirectory;
  final bool Function() _usesPosixModes;
  final Future<ProcessResult> Function(String, List<String>) _runProcess;
  final Future<void> Function(RandomAccessFile lock) _lockExclusive;
  final Future<Directory> Function() _temporaryDirectory;
  final Future<void> Function(FileSystemEntity entry) _deleteEntry;

  Future<Directory>? _run;
  int _opened = 0;
  bool _purgeFailed = false;

  Future<Directory> _root() async {
    final support = await _supportDirectory();
    return Directory(p.join(support.path, 'opened_attachments'));
  }

  /// Removes the copies of every earlier run that has exited, and the legacy
  /// copies in the temp directory. Runs that are still alive are left alone.
  /// Call once at launch, before any attachment is
  /// opened. If a stale run cannot be removed, [prepare] refuses to create new
  /// copies for the rest of this run, so the failure is shown when the owner
  /// opens an attachment.
  ///
  /// Purges hold an exclusive lock on a file in the support directory for their
  /// whole run, so two launches never delete the same copy at once. A launch
  /// that finds another launch's purge running waits for it: the lock is only
  /// held for that purge, and the OS frees it when the holder exits.
  Future<void> purgeStale() async {
    final earlier = _purgeQueue;
    final done = Completer<void>();
    _purgeQueue = done.future;
    await earlier;
    RandomAccessFile? purgeLock;
    try {
      final support = await _supportDirectory();
      purgeLock = await File(
        p.join(support.path, _purgeLockName),
      ).open(mode: FileMode.write);
      await purgeLock.lock(FileLock.blockingExclusive);
      await _purgeRuns();
      final marker = File(p.join(support.path, _legacyDoneName));
      if (await _legacyScanDue(marker) && await _purgeLegacy()) {
        await marker.writeAsString(DateTime.now().toIso8601String());
      }
    } catch (_) {
      _purgeFailed = true;
      rethrow;
    } finally {
      await purgeLock?.close();
      done.complete();
    }
  }

  Future<void> _purgeRuns() async {
    final root = await _root();
    if (!await root.exists()) return;
    await for (final entry in root.list()) {
      if (entry is! Directory) continue;
      // Checked before the live set: a run registers itself in that set before
      // it is published, so a published run is always in one of them. No marker
      // means the run is still being created; leave it.
      if (!await File(p.join(entry.path, _readyName)).exists()) continue;
      if (_liveRuns.containsKey(entry.path)) continue;
      final lock = await File(
        p.join(entry.path, _lockName),
      ).open(mode: FileMode.write);
      try {
        await _lockExclusive(lock);
      } catch (e) {
        await lock.close();
        // Another running instance holds the lock, so its copies stay. Any
        // other failure stops the purge, so stale copies are never left behind
        // without a notice.
        if (e is FileSystemException && _isLockContention(e)) continue;
        rethrow;
      }
      await lock.close();
      if (!await entry.exists()) continue;
      try {
        await _deleteEntry(entry);
      } on FileSystemException catch (e) {
        // The default app still has a copy open. It is removed at a later launch.
        if (_isSharingViolation(e)) {
          await _restoreMarker(entry);
          continue;
        }
        rethrow;
      }
    }
  }

  /// Whether the temp directory must be scanned: no finished scan is recorded,
  /// or the recorded one is a day old. A marker dated in the future, from a
  /// clock that has since moved back, counts as due.
  Future<bool> _legacyScanDue(File marker) async {
    if (!await marker.exists()) return true;
    final age = DateTime.now().difference((await marker.stat()).modified);
    return age < Duration.zero || age >= _legacyScanInterval;
  }

  /// Puts back the marker that a failed recursive delete may have removed.
  /// Without it, every later launch skips the rest of the run for good.
  Future<void> _restoreMarker(Directory run) async {
    if (!await run.exists()) return;
    final marker = File(p.join(run.path, _readyName));
    if (!await marker.exists()) await marker.create();
  }

  /// Removes copies that earlier versions wrote to the temp directory, which on
  /// Linux is the shared `/tmp`. Only regular files with the legacy name are
  /// touched, never an update APK, and links are never followed. A file another
  /// user owns is not this app's to remove, so it is skipped. A copy another
  /// app still has open is skipped too, and returns false so the next launch
  /// scans again. Any other failure stops the purge, as for run copies, so
  /// stale data is not left unnoticed.
  ///
  /// Returns true when no copy was left to retry, so the caller can stop
  /// walking the temp directory on later launches.
  Future<bool> _purgeLegacy() async {
    final temp = await _temporaryDirectory();
    if (!await temp.exists()) return true;
    var complete = true;
    await for (final entry in temp.list(followLinks: false)) {
      if (entry is! File) continue;
      final name = p.basename(entry.path);
      if (!name.startsWith(_legacyPrefix)) continue;
      if (_updateApk.hasMatch(name)) continue;
      try {
        await _deleteEntry(entry);
      } on FileSystemException catch (e) {
        if (_isForeignOwned(e)) continue;
        if (_isSharingViolation(e)) {
          complete = false;
          continue;
        }
        rethrow;
      }
    }
    return complete;
  }

  /// Whether [e] is `EPERM` from deleting a file: the sticky shared `/tmp`
  /// refuses to unlink a file owned by another user. Windows has no such case.
  static bool _isForeignOwned(FileSystemException e) {
    if (Platform.isWindows) return false;
    return e.osError?.errorCode == 1; // EPERM
  }

  /// Whether [e] is a sharing violation from deleting a file or run directory
  /// that another process still has open, such as a copy the default app is
  /// showing. Errno 32 is ERROR_SHARING_VIOLATION on Windows; on POSIX it is
  /// EPIPE, which unlink and rmdir never return, so no platform check is needed.
  static bool _isSharingViolation(FileSystemException e) =>
      e.osError?.errorCode == 32;

  /// Whether [e] is a non-blocking lock that another process holds. The errno
  /// differs by platform: EAGAIN on POSIX, ERROR_LOCK_VIOLATION on Windows.
  static bool _isLockContention(FileSystemException e) {
    final code = e.osError?.errorCode;
    if (Platform.isWindows) return code == 33;
    final eagain = Platform.isMacOS || Platform.isIOS ? 35 : 11;
    return code == eagain || code == 13; // EAGAIN or EACCES
  }

  /// Ends this run's hold on its copies, so a later purge may remove them. The
  /// process does the same on exit.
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
    if (_purgeFailed) {
      throw FileSystemException(
        'Earlier attachment copies could not be removed; '
        'opening attachments is unavailable until the next launch',
      );
    }
    final run = await _runDir();
    // Each open gets a new directory, so reopening an attachment never
    // truncates a copy that a viewer from an earlier open may still be reading.
    final copyDir = Directory(p.join(run.path, 'open-${_opened++}'));
    await copyDir.create();
    await _chmod(copyDir.path, '700');
    // Attachment ids and names are user-supplied; strip path separators so they
    // can't escape the copy directory.
    final safeId = _oneComponent(id);
    final safeName = _oneComponent(name);
    final path = p.join(copyDir.path, 'planka-$safeId-$safeName');
    if (!p.isWithin(copyDir.path, path)) {
      throw FileSystemException('copy would leave its directory', path);
    }
    await File(path).create(exclusive: true);
    await _chmod(path, '600');
    return path;
  }

  static String _oneComponent(String s) => s.replaceAll(RegExp(r'[/\\]'), '_');

  Future<Directory> _runDir() {
    return _run ??= _createRun().catchError((Object e) {
      _run = null;
      throw e;
    });
  }

  Future<Directory> _createRun() async {
    final root = await _root();
    await root.create(recursive: true);
    await _chmod(root.path, '700');
    final random = Random.secure();
    final token = List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    final run = Directory(p.join(root.path, 'run-$token'));
    await run.create();
    await _chmod(run.path, '700');
    final lockFile = File(p.join(run.path, _lockName));
    await lockFile.create();
    await _chmod(lockFile.path, '600');
    final lock = await lockFile.open(mode: FileMode.write);
    try {
      await _lockExclusive(lock);
    } catch (_) {
      await lock.close();
      rethrow;
    }
    _liveRuns[run.path] = lock;
    // Published last, once the lock is held: purgeStale skips the run until
    // this marker exists.
    await File(p.join(run.path, _readyName)).create();
    return run;
  }

  // Dart's stdlib has no chmod. Unlike the best-effort restrict in
  // FileKeyValueStore, a failure here must stop the download. Only Linux and
  // macOS have POSIX modes that apply here; Windows uses ACLs, and iOS and
  // Android keep copies in the app sandbox, where launching chmod is not
  // allowed.
  Future<void> _chmod(String path, String mode) async {
    if (!_usesPosixModes()) return;
    final result = await _runProcess('chmod', [mode, path]);
    if (result.exitCode != 0) {
      throw FileSystemException('chmod $mode failed', path);
    }
  }
}
