import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../security_redaction.dart';
import 'profile_lock.dart';

export 'profile_lock.dart';

/// Minimal secure-storage surface so tests can inject an in-memory fake.
abstract class SecureKeyValueStore {
  const SecureKeyValueStore();

  Future<String?> read(String key);
  Future<bool> containsKey(String key) async => await read(key) != null;
  Future<void> write(String key, String value);
  Future<void> delete(String key);

  bool get shouldPruneExpiredAccounts => false;
}

/// File-backed stores must remove interrupted-write temporary files before
/// account data can be reconciled with the keyring.
abstract interface class TemporaryFileCleaner implements SecureKeyValueStore {
  Future<void> removeTemporaryFiles();
}

/// A user-visible explanation for account storage fallback or failure.
enum KeyringFallbackNotice {
  usingFileStorage(0),
  expiredAccountPruningFailed(1),
  expiredAccountSelectionFailed(1),
  profileStorageUnavailable(2),
  savedAccountsUnavailable(3),
  corruptProfileData(4),
  signInBlocked(5);

  const KeyringFallbackNotice(this.priority);

  final int priority;
}

typedef KeyringFallbackCallback = void Function(KeyringFallbackNotice notice);

enum _AccountStorageKey {
  accounts('accounts'),
  removalFailures('accountRemovalFailures'),
  currentAccountId('currentAccountId'),
  accountsRecovery('accounts.corruptRecovery');

  const _AccountStorageKey(this.storageKey);

  final String storageKey;

  static _AccountStorageKey? maybeFromStorageKey(String key) {
    for (final candidate in values) {
      if (candidate.storageKey == key) return candidate;
    }
    return null;
  }
}

/// The kind of a failure for a log line: the Secret Service code for a
/// PlatformException, the OS errno for a FileSystemException (EACCES and EBUSY
/// tell different causes apart), and the type otherwise. Messages and paths are
/// never logged, since a message can quote a value.
String _failureKind(Object error) => switch (error) {
  PlatformException(:final code) => 'PlatformException($code)',
  FileSystemException(:final osError) when osError != null =>
    'FileSystemException(${osError.errorCode})',
  ProcessException(:final errorCode) =>
    'ProcessException($errorCode)',
  _ => '${error.runtimeType}',
};

class FlutterSecureKeyValueStore extends SecureKeyValueStore {
  final FlutterSecureStorage _storage;
  const FlutterSecureKeyValueStore([
    this._storage = const FlutterSecureStorage(),
  ]);

  @override
  Future<String?> read(String key) => _storage.read(key: key);
  @override
  Future<bool> containsKey(String key) => _storage.containsKey(key: key);
  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);
  @override
  Future<void> delete(String key) => _storage.delete(key: key);
}

/// Desktop store that keeps each value in an owner-only file under [_dir],
/// avoiding the OS keychain — which on a local desktop build needs code-signing
/// entitlements the build doesn't have. Filesystem permissions are the
/// protection (real at-rest encryption would need a key with nowhere safe to
/// live without a keychain).
class FileKeyValueStore extends SecureKeyValueStore
    implements TemporaryFileCleaner {
  final Directory _dir;
  final KeyringFallbackCallback? onFallback;
  final Future<void> Function(File file)? _deleteTemporaryFile;
  final Future<ProcessResult> Function(
    String executable,
    List<String> arguments,
  )?
  _runProcess;
  Future<void>? _tidied;
  Future<void>? _directoryRestriction;
  FileKeyValueStore(
    this._dir, {
    this.onFallback,
    Future<void> Function(File file)? deleteTemporaryFile,
    Future<ProcessResult> Function(String executable, List<String> arguments)?
    runProcess,
  }) : _deleteTemporaryFile = deleteTemporaryFile,
       _runProcess = runProcess;

  File _fileFor(String key) => File('${_dir.path}/$key');

  /// Removes the temporary files that an interrupted write left, once per
  /// store. Such a file can hold a token, so it must not outlive the write that
  /// created it. Fails while one cannot be removed. A failed attempt is not
  /// cached, so the next call tries again.
  @override
  Future<void> removeTemporaryFiles() {
    final pending = _tidied ??= _removeTemporaryFiles();
    return pending.catchError((Object error) {
      _tidied = null;
      throw error;
    });
  }

  /// Reads, writes and deletes clear the temporary files first, best effort: a
  /// file that cannot be removed does not stop the operation, and is logged.
  Future<void> _tidy() => removeTemporaryFiles().catchError((Object error) {
    _logFileFailure('temporary cleanup', error);
    onFallback?.call(KeyringFallbackNotice.profileStorageUnavailable);
  });

  /// Every temporary file is tried, so one that cannot be removed does not stop
  /// the others from being removed. A file that another instance removed first
  /// is not a failure. The error reports the first file that remains, with its
  /// path and OS error.
  Future<void> _removeTemporaryFiles() async {
    if (!await _dir.exists()) return;
    FileSystemException? failure;
    await for (final entry in _dir.list()) {
      if (entry is! File || !entry.path.endsWith('.tmp')) continue;
      try {
        await (_deleteTemporaryFile?.call(entry) ?? entry.delete());
      } on FileSystemException catch (e) {
        if (!await entry.exists()) continue;
        _logFileFailure('temporary cleanup', e);
        failure ??= FileSystemException(
          'temporary file cannot be removed',
          entry.path,
          e.osError,
        );
      }
    }
    if (failure != null) throw failure;
  }

  /// Logs a failed file operation by its failure kind and file name. The full
  /// path is left out, since it shows the home directory.
  static void _logFileFailure(String operation, Object error) {
    final path = error is FileSystemException ? error.path : null;
    // A logger must not throw, so a missing or empty path names nothing.
    final name = path == null || path.isEmpty
        ? null
        : Uri.file(path).pathSegments.last;
    final target = name == null ? '' : ' for $name';
    debugPrint(
      'FileKeyValueStore $operation failed$target: ${_failureKind(error)}',
    );
  }

  static bool _isNotFound(FileSystemException error) {
    // ENOENT and ERROR_FILE_NOT_FOUND are 2; Windows also uses 3 for a
    // missing parent path. Other stat or access errors must remain failures.
    final code = error.osError?.errorCode;
    return code == 2 || (Platform.isWindows && code == 3);
  }

  @override
  Future<String?> read(String key) async {
    await _tidy();
    final f = _fileFor(key);
    try {
      return await f.readAsString();
    } on FileSystemException catch (e) {
      if (_isNotFound(e)) return null;
      rethrow;
    }
  }

  @override
  Future<bool> containsKey(String key) async {
    await _tidy();
    return _fileFor(key).exists();
  }

  /// Writes beside the file and renames it into place, so a write that fails
  /// part way leaves the previous value intact.
  @override
  Future<void> write(String key, String value) async {
    await _tidy();
    await _dir.create(recursive: true);
    await (_directoryRestriction ??= _restrict(_dir.path, '700'));
    final f = _fileFor(key);
    final temp = File('${f.path}.tmp');
    try {
      await temp.writeAsString(value);
      await _restrict(temp.path, '600');
      await temp.rename(f.path);
    } on Object {
      try {
        await temp.delete();
      } on Object catch (e) {
        // The partial file cannot be removed; the previous value still stands.
        _logFileFailure('partial write cleanup', e);
      }
      rethrow;
    }
  }

  @override
  Future<void> delete(String key) async {
    await _tidy();
    final f = _fileFor(key);
    try {
      await f.delete();
    } on FileSystemException catch (e) {
      if (!_isNotFound(e)) rethrow;
    }
  }

  // ponytail: Dart's stdlib has no chmod, so shell out. Best-effort — a failure
  // just leaves default perms, it must not crash session restore. No-op on
  // Windows (different permission model).
  Future<void> _restrict(String path, String mode) async {
    if (Platform.isWindows) return;
    try {
      final result =
          await (_runProcess?.call('chmod', [mode, path]) ??
              Process.run('chmod', [mode, path]));
      if (result.exitCode != 0) {
        _logFileFailure(
          'chmod',
          ProcessException('chmod', [mode, path], '', result.exitCode),
        );
      }
    } on Object catch (e) {
      _logFileFailure('chmod', e);
    }
  }
}

/// Opens a store only for the instance that holds its profile lock. The lock is
/// tried once per store, so an instance that lost it stays out.
class ProfileLockedStore extends SecureKeyValueStore {
  ProfileLockedStore(this._store, this._lock);

  final SecureKeyValueStore _store;
  final ProfileLock _lock;
  Future<bool>? _acquired;

  @override
  bool get shouldPruneExpiredAccounts => _store.shouldPruneExpiredAccounts;

  Future<void> _open() async {
    final held = await (_acquired ??= _lock.acquire());
    if (!held) throw const AppAlreadyOpenException();
  }

  @override
  Future<String?> read(String key) async {
    await _open();
    return _store.read(key);
  }

  @override
  Future<bool> containsKey(String key) async {
    await _open();
    return _store.containsKey(key);
  }

  @override
  Future<void> write(String key, String value) async {
    await _open();
    return _store.write(key, value);
  }

  @override
  Future<void> delete(String key) async {
    await _open();
    return _store.delete(key);
  }
}

/// Thrown when an account cannot be persisted because the desktop platform
/// reports no home directory. The message is the user-facing cause.
class AccountStorageUnavailableException implements Exception {
  const AccountStorageUnavailableException();

  @override
  String toString() =>
      'No home directory is set, so this account cannot be saved.';
}

/// Profile state could not be verified, so no saved account can be opened.
class CorruptProfileStateException implements Exception {
  const CorruptProfileStateException({this.blocksSignIn = true});

  final bool blocksSignIn;

  @override
  String toString() => 'Saved profile data could not be verified.';
}

/// A marker or rollback record is unavailable, so sign-in must stay blocked.
class ProfileStateUnavailableException extends CorruptProfileStateException {
  const ProfileStateUnavailableException();
}

/// Desktop store for a process with no home directory. It reads nothing and
/// writes nothing: no fallback location is ever touched, and saving fails with
/// [AccountStorageUnavailableException] so no account is kept in memory.
class NoHomeKeyValueStore extends SecureKeyValueStore
    implements TemporaryFileCleaner {
  const NoHomeKeyValueStore();

  @override
  Future<String?> read(String key) async => null;
  @override
  Future<bool> containsKey(String key) async => false;
  @override
  Future<void> write(String key, String value) async =>
      throw const AccountStorageUnavailableException();
  @override
  Future<void> delete(String key) async {}

  @override
  Future<void> removeTemporaryFiles() async {}
}

/// The Linux desktop store for a profile whose home directory is [home]: the
/// Secret Service keyring over the owner-only file store under
/// `$home/.planka_app`. With no home directory it is the no-home store, which
/// persists nothing, so no keyring copy is read or rewritten.
SecureKeyValueStore linuxKeyValueStore({
  required String? home,
  SecureKeyValueStore keyring = const FlutterSecureKeyValueStore(),
  ProfileLock? lock,
  KeyringFallbackCallback? onFallback,
}) {
  if (home == null) return const NoHomeKeyValueStore();
  final dir = Directory('$home/.planka_app');
  return ProfileLockedStore(
    LinuxKeyringStore(
      keyring: keyring,
      files: FileKeyValueStore(dir, onFallback: onFallback),
      onFallback: onFallback,
    ),
    lock ?? FileProfileLock(dir, log: debugPrint),
  );
}

/// Linux desktop store. Values live in the Secret Service keyring when one is
/// reachable, and in the owner-only file store otherwise.
///
/// The keyring is authoritative for a key unless the file store holds a
/// fallback marker for it. A replace marker makes the file value replace the
/// keyring copy. A merge marker makes the file value combine with the keyring
/// copy. A fallback write or delete stores its file change, then its marker.
/// Markers hold key names and their kind only.
///
/// A flag in the file store records that this profile's keyring has held
/// account data. On a flagged profile, a key the launch has not read from the
/// keyring never serves an unmarked file copy, and a fallback write to it is
/// a merge marker.
///
/// Each launch with a reachable keyring reconciles before reading. A marked
/// file value is applied first. An unmarked file value is an upgrade when the
/// keyring holds nothing for the key and stale otherwise. A failed step keeps
/// the file and its marker, and the launch uses the file store.
enum _FallbackMarkerKind {
  replace,
  merge;

  static _FallbackMarkerKind parse(String value) => switch (value) {
    'replace' => _FallbackMarkerKind.replace,
    'merge' => _FallbackMarkerKind.merge,
    _ => throw const FormatException('unknown fallback marker kind'),
  };
}

enum _RollbackRecovery { none, committed, pending, unavailable }

class _RollbackRecord {
  const _RollbackRecord({
    required this.fileValue,
    required this.marker,
    required this.state,
  });

  final String? fileValue;
  final _FallbackMarkerKind? marker;
  final _RollbackRecovery state;

  static _RollbackRecord decode(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map ||
        !decoded.containsKey('file') ||
        !decoded.containsKey('marker') ||
        !decoded.containsKey('state')) {
      throw const FormatException('malformed rollback record');
    }
    final fileValue = decoded['file'];
    if (fileValue != null && fileValue is! String) {
      throw const FormatException('malformed rollback file value');
    }
    final markerValue = decoded['marker'];
    if (markerValue != null && markerValue is! String) {
      throw const FormatException('malformed rollback marker');
    }
    return _RollbackRecord(
      fileValue: fileValue as String?,
      marker: markerValue == null
          ? null
          : _FallbackMarkerKind.parse(markerValue as String),
      state: switch (decoded['state']) {
        'committed' => _RollbackRecovery.committed,
        'pending' => _RollbackRecovery.pending,
        _ => throw const FormatException('malformed rollback state'),
      },
    );
  }

  String encode() => jsonEncode({
    'file': fileValue,
    'marker': marker?.name,
    'state': state.name,
  });
}

class _AccountListState {
  const _AccountListState({
    this.servedKeyringAccounts = false,
    this.removalStateUnavailable = false,
    this.replacedListHadNoRemovalState = false,
    this.servedPartialList = false,
  });

  static const initial = _AccountListState();

  final bool servedKeyringAccounts;
  final bool removalStateUnavailable;
  final bool replacedListHadNoRemovalState;
  final bool servedPartialList;

  _AccountListState copyWith({
    bool? servedKeyringAccounts,
    bool? removalStateUnavailable,
    bool? replacedListHadNoRemovalState,
    bool? servedPartialList,
  }) => _AccountListState(
    servedKeyringAccounts:
        servedKeyringAccounts ?? this.servedKeyringAccounts,
    removalStateUnavailable:
        removalStateUnavailable ?? this.removalStateUnavailable,
    replacedListHadNoRemovalState:
        replacedListHadNoRemovalState ?? this.replacedListHadNoRemovalState,
    servedPartialList: servedPartialList ?? this.servedPartialList,
  );
}

class LinuxKeyringStore extends SecureKeyValueStore {
  /// Every key [AccountStore] writes.
  static final _storedKeys = _AccountStorageKey.values;

  /// Marker names share the file store with data keys, so no data key may use
  /// this prefix.
  static const _markerPrefix = 'fallback.';
  static const _rollbackPrefix = 'rollback.';
  static const _replaceKind = _FallbackMarkerKind.replace;
  static const _mergeKind = _FallbackMarkerKind.merge;

  /// Records that this profile's keyring has held account data.
  static const _flagKey = 'keyringHeld';

  final SecureKeyValueStore _keyring;
  final SecureKeyValueStore _files;
  final KeyringFallbackCallback? onFallback;
  Future<void>? _migration;
  var _keyringActive = false;
  var _keyringUnavailable = false;
  var _fileStorageUnavailable = false;
  var _corruptProfileData = false;
  var _removalStateCorrupt = false;
  var _usingFileStorageNoticeReported = false;
  var _savedAccountsUnavailableLogged = false;
  final _keyringFailuresLogged = <String>{};

  /// Whether this profile is flagged. An unreadable flag counts as set.
  var _flagged = false;

  /// Whether the flag is known to be in the file store.
  var _flagStored = false;

  /// Values that are authoritative for this launch, including verified state
  /// read while reconciling accounts. Reads return them first, so a fallback
  /// cannot discard a value already verified in the keyring.
  final _launchValues = <_AccountStorageKey, String?>{};
  // Cached account lists still need to register their ids as keyring-backed.
  final _keyringBackedLaunchValues = <_AccountStorageKey>{};

  /// Keys whose rollback records could not be read or recovered. Their values
  /// are never served until a later recovery verifies the journal.
  final _unavailableRollbackKeys = <_AccountStorageKey>{};

  /// The keyring copy of each key this launch has read successfully. A read
  /// that found no value is recorded as null. This set survives cache cleanup
  /// when a later keyring call fails, so a confirmed absence still distinguishes
  /// a replace from a partial merge.
  final _keyringReads = <_AccountStorageKey, String?>{};
  final _successfulKeyringReads = <_AccountStorageKey>{};
  // A marker read failed after a successful keyring read. Keep that value
  // until a file read retries the marker and decides whether it still applies.
  final _markerRetryKeys = <_AccountStorageKey>{};
  // Keep the removal keyring base available if staging its merge fails.
  var _removalMergeBaseVerified = false;
  // A complete removal set read or merged during reconciliation remains valid
  // if a later keyring or file operation fails in this launch.
  var _removalStateVerified = false;

  var _accountListState = _AccountListState.initial;

  @override
  bool get shouldPruneExpiredAccounts =>
      _accountListState.servedPartialList;

  /// Account ids from the launch probe or pre-merge snapshot let file-backed
  /// account lists tell whether they still include accounts from the keyring.
  final _knownKeyringAccountIds = <String>{};

  LinuxKeyringStore({
    required SecureKeyValueStore keyring,
    required SecureKeyValueStore files,
    this.onFallback,
  }) : assert(
         _storedKeys.every(
           (key) =>
               !key.storageKey.startsWith(_markerPrefix) &&
               !key.storageKey.startsWith(_rollbackPrefix),
         ),
         'data keys must not use a recovery prefix',
       ),
       assert(
         !_storedKeys.any((key) => key.storageKey == _flagKey) &&
             !_flagKey.startsWith(_markerPrefix) &&
             !_flagKey.startsWith(_rollbackPrefix),
         'the flag key must not collide with data or marker keys',
       ),
       _keyring = keyring,
       _files = files;

  static String _markerKey(String key) => '$_markerPrefix$key';
  static String _rollbackKey(String key) => '$_rollbackPrefix$key';
  static String _rollbackRecord(
    String? fileValue,
    _FallbackMarkerKind? marker, {
    required bool committed,
  }) => _RollbackRecord(
    fileValue: fileValue,
    marker: marker,
    state: committed
        ? _RollbackRecovery.committed
        : _RollbackRecovery.pending,
  ).encode();

  /// Parses a fallback marker once. An unknown value is corrupt state, never an
  /// absent marker, so callers fail closed instead of importing a stale file.
  Future<_FallbackMarkerKind?> _markerKind(String key) async {
    final value = await _files.read(_markerKey(key));
    if (value == null) return null;
    return _FallbackMarkerKind.parse(value);
  }

  static const _removalKey = _AccountStorageKey.removalFailures;

  /// The keyring entry that holds a key's value before a merge overwrites it.
  static String _preMergeKey(String key) => '$key.premerge';

  /// The file-store record that a key's merge is staged. It holds the key name.
  static String _stagedKey(String key) => 'staged.$key';

  /// Logs that a step did not verify, naming the step and the key only, and
  /// reports the failure.
  static bool _unverified(String step, String key, String errorKind) {
    debugPrint('LinuxKeyringStore $step did not verify for $key: $errorKind');
    return false;
  }

  static _AccountStorageKey? _dataKey(String key) =>
      _AccountStorageKey.maybeFromStorageKey(key);

  bool _hasLaunchValue(String key) {
    final dataKey = _dataKey(key);
    return dataKey != null && _launchValues.containsKey(dataKey);
  }

  String? _launchValue(String key) {
    final dataKey = _dataKey(key);
    return dataKey == null ? null : _launchValues[dataKey];
  }

  String? _cachedLaunchValue(String key) {
    final value = _launchValue(key);
    if (key == _AccountStorageKey.accounts.storageKey &&
        _keyringBackedLaunchValues.contains(_AccountStorageKey.accounts)) {
      _rememberKeyringAccounts(value);
    }
    return value;
  }

  void _setLaunchValue(
    String key,
    String? value, {
    bool keyringBacked = false,
  }) {
    final dataKey = _dataKey(key);
    if (dataKey == null) return;
    if (dataKey == _removalKey) _removalStateVerified = false;
    _launchValues[dataKey] = value;
    if (keyringBacked) {
      _keyringBackedLaunchValues.add(dataKey);
    } else {
      _keyringBackedLaunchValues.remove(dataKey);
    }
  }

  void _removeLaunchValue(String key) {
    final dataKey = _dataKey(key);
    if (dataKey == null) return;
    if (dataKey == _removalKey) _removalStateVerified = false;
    _launchValues.remove(dataKey);
    _keyringBackedLaunchValues.remove(dataKey);
  }

  void _rememberVerifiedRemovalState(String? value) {
    _setLaunchValue(_removalKey.storageKey, value);
    _removalStateVerified = true;
    _accountListState = _accountListState.copyWith(
      removalStateUnavailable: false,
    );
  }

  void _rememberVerifiedKeyringValue(String key, String? value) {
    if (key == _removalKey.storageKey) {
      if (value != null) _decodeRemovalFailures(value);
      _rememberVerifiedRemovalState(value);
      return;
    }
    _setLaunchValue(
      key,
      value,
      keyringBacked: key == _AccountStorageKey.accounts.storageKey,
    );
  }

  bool _hasKeyringRead(String key) {
    final dataKey = _dataKey(key);
    return dataKey != null && _keyringReads.containsKey(dataKey);
  }

  bool _hasSuccessfulKeyringRead(String key) {
    final dataKey = _dataKey(key);
    return dataKey != null && _successfulKeyringReads.contains(dataKey);
  }

  String? _keyringRead(String key) {
    final dataKey = _dataKey(key);
    return dataKey == null ? null : _keyringReads[dataKey];
  }

  void _rememberKeyringRead(String key, String? value) {
    final dataKey = _dataKey(key);
    if (dataKey == null) return;
    _keyringReads[dataKey] = value;
    _successfulKeyringReads.add(dataKey);
  }

  void _forgetCachedKeyringRead(String key) {
    final dataKey = _dataKey(key);
    if (dataKey != null) _keyringReads.remove(dataKey);
  }

  void _forgetEmptyKeyringReads() =>
      _keyringReads.removeWhere((_, value) => value == null);

  bool _rollbackUnavailable(String key) {
    final dataKey = _dataKey(key);
    return dataKey != null && _unavailableRollbackKeys.contains(dataKey);
  }

  void _setRollbackUnavailable(String key, bool unavailable) {
    final dataKey = _dataKey(key);
    if (dataKey == null) return;
    if (unavailable) {
      _unavailableRollbackKeys.add(dataKey);
    } else {
      _unavailableRollbackKeys.remove(dataKey);
    }
  }

  void _reportKeyringFailure(String operation, String key, Object error) {
    _disableKeyring(operation: operation, key: key, error: error);
  }

  void _disableKeyring({
    String? operation,
    String? key,
    Object? error,
    KeyringFallbackNotice? notice = KeyringFallbackNotice.usingFileStorage,
  }) {
    _keyringUnavailable = true;
    _keyringActive = false;
    if (operation != null && key != null && error != null) {
      final signature = '$operation:$key:${_failureKind(error)}';
      if (_keyringFailuresLogged.add(signature)) {
        _logFailure(operation, key, error);
      }
    }
    if (notice == KeyringFallbackNotice.usingFileStorage) {
      _reportUsingFileStorage();
    } else if (notice != null) {
      onFallback?.call(notice);
    }
  }

  void _reportUsingFileStorage() {
    if (_usingFileStorageNoticeReported) return;
    _usingFileStorageNoticeReported = true;
    onFallback?.call(KeyringFallbackNotice.usingFileStorage);
  }

  void _reportFileStorageFailure(String operation, String key, Object error) {
    if (!_fileStorageUnavailable) {
      _fileStorageUnavailable = true;
      onFallback?.call(KeyringFallbackNotice.profileStorageUnavailable);
    }
    _logFailure(operation, key, error);
  }

  void _reportCorruptProfileData(String operation, String key, Object error) {
    if (key == _removalKey.storageKey) _removalStateCorrupt = true;
    _corruptProfileData = true;
    _logFailure(operation, key, error);
    onFallback?.call(KeyringFallbackNotice.corruptProfileData);
  }

  void _reportSavedAccountsUnavailable() {
    if (!_savedAccountsUnavailableLogged) {
      _savedAccountsUnavailableLogged = true;
      debugPrint(
        'LinuxKeyringStore saved accounts unavailable: flagged key was not read',
      );
    }
    onFallback?.call(KeyringFallbackNotice.savedAccountsUnavailable);
  }

  /// Logs the operation, the key and the error kind only. An error's text can
  /// quote a value, such as a FormatException's source, so it is never logged.
  /// See [_failureKind] for what the kind carries.
  static void _logFailure(String operation, String key, Object error) {
    debugPrint(
      'LinuxKeyringStore $operation failed for $key: ${_failureKind(error)}',
    );
  }

  Future<bool> _keyringReady() async {
    await (_migration ??= _migrate());
    return _keyringActive;
  }

  /// Reads the flag, then probes the keyring, so a keyring that is down does not
  /// start the launch as keyring-active. A value probe counts as a read. For a
  /// replace-marked accounts key, only presence is checked because the file
  /// value supersedes the keyring value.
  /// Platform and missing-plugin failures mean the keyring cannot be used for
  /// this launch. Unexpected errors propagate to the caller.
  Future<void> _migrate() async {
    _flagged = await _readFlag();
    if (!await _restorePendingRollbacks()) return;
    final probeKey = _AccountStorageKey.accounts.storageKey;
    var probeStorageKey = probeKey;
    var probeOnlyChecksPresence = false;
    try {
      final marker = await _markerKind(probeKey);
      if (marker == _mergeKind &&
          await _files.read(_stagedKey(probeKey)) != null) {
        probeStorageKey = _preMergeKey(probeKey);
      } else if (marker == _replaceKind) {
        probeOnlyChecksPresence = true;
        if (_flagged) {
          // A failed file read must not let fallback serve this replacement
          // before the removal state has been checked.
          _accountListState = _accountListState.copyWith(
            removalStateUnavailable: true,
          );
          if (await _files.read(probeKey) == null) {
            _accountListState = _accountListState.copyWith(
              removalStateUnavailable: false,
            );
          }
        }
      }
    } on FormatException catch (e) {
      _reportCorruptProfileData('probe', probeKey, e);
      return;
    } on FileSystemException catch (e) {
      _reportFileStorageFailure('probe', probeKey, e);
      return;
    }
    try {
      if (probeOnlyChecksPresence) {
        await _keyring.containsKey(probeStorageKey);
      } else {
        final probeValue = await _keyring.read(probeStorageKey);
        if (probeStorageKey == probeKey) {
          _rememberKeyringRead(probeKey, probeValue);
        }
        _rememberKeyringAccountIds(probeValue);
      }
    } on PlatformException catch (e) {
      _reportKeyringFailure('probe', probeKey, e);
      await _restorePendingRollbacks();
      return;
    } on MissingPluginException catch (e) {
      _reportKeyringFailure('probe', probeKey, e);
      await _restorePendingRollbacks();
      return;
    }
    final reconciled = await _reconcile();
    if (reconciled && !_keyringUnavailable) {
      _keyringActive = true;
    } else if (!_keyringUnavailable) {
      _disableKeyring(
        notice: _fileStorageUnavailable || _corruptProfileData
            ? null
            : KeyringFallbackNotice.usingFileStorage,
      );
    }
  }

  Future<bool> _readFlag() async {
    try {
      _flagStored = await _files.read(_flagKey) != null;
      return _flagStored;
    } on FileSystemException catch (e) {
      _reportFileStorageFailure('flag read', _flagKey, e);
      return true;
    }
  }

  /// Writes the flag before any value is held only in the keyring. Throws if
  /// the file store cannot take it.
  Future<void> _ensureFlag() async {
    if (_flagStored) return;
    await _files.write(_flagKey, 'true');
    _flagStored = true;
    _flagged = true;
  }

  /// Reconciles every key. A key that fails before its value is committed drops
  /// its keyring read, so the file store answers it. A committed read stays
  /// authoritative if only cleanup fails. The other keys still reconcile.
  /// Returns false if any key failed, and the launch then uses the file store.
  Future<bool> _reconcile() async {
    final temporaryFilesRemoved = await _removeStaleTemporaryFiles();
    final rollbacksRestored = await _restorePendingRollbacks();
    if (!temporaryFilesRemoved || !rollbacksRestored) return false;
    if (!await _clearLeftovers()) return false;
    if (!await _stageLegacyValues()) return false;
    var allReconciled = true;
    for (final storageKey in _storedKeys) {
      final key = storageKey.storageKey;
      if (await _reconcileKey(storageKey)) continue;
      if (!_hasLaunchValue(key) &&
          !_markerRetryKeys.contains(storageKey) &&
          !(storageKey == _removalKey && _removalMergeBaseVerified)) {
        _forgetCachedKeyringRead(key);
      }
      allReconciled = false;
    }
    if (!allReconciled &&
        _keyringUnavailable &&
        _accountListState.replacedListHadNoRemovalState &&
        !_hasLaunchValue(_removalKey.storageKey)) {
      _accountListState = _accountListState.copyWith(
        removalStateUnavailable: true,
      );
    }
    return allReconciled;
  }

  /// Recovers interrupted fallback writes before an unmarked file can be
  /// staged as a legacy upgrade. Pending writes restore the prior value;
  /// committed writes only need their recovery record removed.
  Future<bool> _restorePendingRollbacks() async {
    var allRestored = true;
    for (final storageKey in _storedKeys) {
      final key = storageKey.storageKey;
      if (await _restoreRollbackForKey(key) != _RollbackRecovery.unavailable) {
        continue;
      }
      allRestored = false;
    }
    if (!allRestored) _forgetEmptyKeyringReads();
    return allRestored;
  }

  /// Recovers one key without touching another key's in-flight transaction.
  Future<_RollbackRecovery> _restoreRollbackForKey(String key) async {
    final rollbackKey = _rollbackKey(key);
    try {
      final raw = await _files.read(rollbackKey);
      if (raw == null) {
        _setRollbackUnavailable(key, false);
        return _RollbackRecovery.none;
      }
      final record = _RollbackRecord.decode(raw);
      if (record.state == _RollbackRecovery.committed) {
        _setRollbackUnavailable(key, false);
        _removeLaunchValue(key);
        try {
          await _files.delete(rollbackKey);
        } on FileSystemException catch (e) {
          _reportFileStorageFailure('rollback cleanup', key, e);
          return _RollbackRecovery.unavailable;
        }
        return _RollbackRecovery.committed;
      }
      final previousFile = record.fileValue;
      final previousMarker = record.marker;

      if (previousFile == null) {
        await _files.delete(key);
      } else {
        await _files.write(key, previousFile);
      }
      if (previousMarker == null) {
        await _files.delete(_markerKey(key));
      } else {
        await _files.write(_markerKey(key), previousMarker.name);
      }
      await _files.delete(rollbackKey);
      _setRollbackUnavailable(key, false);
      _removeLaunchValue(key);
      return _RollbackRecovery.pending;
    } on FormatException catch (e) {
      _setRollbackUnavailable(key, true);
      _reportCorruptProfileData('rollback recovery', key, e);
      return _RollbackRecovery.unavailable;
    } on FileSystemException catch (e) {
      _setRollbackUnavailable(key, true);
      _reportFileStorageFailure('rollback recovery', key, e);
      return _RollbackRecovery.unavailable;
    }
  }

  /// A temporary file that a crash left can hold a token, so the keyring is not
  /// activated over it. The keyring reads this launch has made stay usable, as
  /// they do after a failed leftover clear.
  Future<bool> _removeStaleTemporaryFiles() async {
    final files = _files;
    if (files is! TemporaryFileCleaner) {
      throw StateError('File store cannot remove temporary files');
    }
    try {
      await files.removeTemporaryFiles();
      return true;
    } on FileSystemException catch (e) {
      _reportFileStorageFailure('temporary cleanup', 'profile', e);
      // A cached null here would hide the unmarked file value, so drop it, as
      // the other early returns do.
      _forgetEmptyKeyringReads();
      return false;
    }
  }

  /// Marks every unmarked file value that has no keyring copy as a replace
  /// marker, before any flag can be set. A launch that stops partway then keeps
  /// each legacy value served. Returns false if a value cannot be staged, and
  /// the launch reconciles nothing.
  Future<bool> _stageLegacyValues() async {
    for (final storageKey in _storedKeys) {
      final key = storageKey.storageKey;
      try {
        if (await _markerKind(key) != null) continue;
        if (await _files.read(key) == null) continue;
        if (await _readKeyring(key) == null) {
          await _files.write(_markerKey(key), _FallbackMarkerKind.replace.name);
        }
      } on PlatformException catch (e) {
        _reportKeyringFailure('stage', key, e);
        _forgetEmptyKeyringReads();
        return false;
      } on MissingPluginException catch (e) {
        _reportKeyringFailure('stage', key, e);
        _forgetEmptyKeyringReads();
        return false;
      } on FormatException catch (e) {
        _reportCorruptProfileData('stage', key, e);
        _forgetEmptyKeyringReads();
        return false;
      } on FileSystemException catch (e) {
        _reportFileStorageFailure('stage', key, e);
        // A cached null here would hide the unmarked file value, so drop it. A
        // value the keyring did hold is still a valid read.
        _forgetEmptyKeyringReads();
        return false;
      }
    }
    return true;
  }

  /// The keyring copy of [key] for this launch. It is read once, so the probe's
  /// read serves every later step that needs the same value.
  Future<String?> _readKeyring(String key) async {
    if (_hasKeyringRead(key)) return _keyringRead(key);
    final value = await _keyring.read(key);
    _rememberKeyringRead(key, value);
    return value;
  }

  Future<bool> _reconcileKey(_AccountStorageKey storageKey) async {
    final key = storageKey.storageKey;
    try {
      final _FallbackMarkerKind? marker;
      try {
        marker = await _markerKind(key);
      } on FileSystemException {
        if (_hasSuccessfulKeyringRead(key)) {
          _markerRetryKeys.add(storageKey);
        }
        rethrow;
      }
      final String? fileValue;
      try {
        fileValue = await _files.read(key);
      } on FileSystemException catch (e) {
        // The keyring remains authoritative when an unmarked file cannot be
        // checked. Keep any verified value available for this launch.
        if (marker == null && _hasSuccessfulKeyringRead(key)) {
          _reportFileStorageFailure('reconcile', key, e);
          _rememberVerifiedKeyringValue(key, _keyringRead(key));
          return false;
        }
        rethrow;
      }
      final bool reconciled;
      if (marker == _FallbackMarkerKind.merge) {
        reconciled = await _restoreMerged(storageKey, fileValue);
      } else if (marker != null) {
        reconciled = await _restoreReplaced(key, fileValue);
      } else if (fileValue != null) {
        reconciled = await _adoptUnmarked(key, fileValue);
      } else {
        // With no file value, reading the keyring copy is this key's reconcile.
        await _readKeyring(key);
        reconciled = true;
      }
      if (!reconciled) return false;
      if (storageKey == _removalKey &&
          _accountListState.removalStateUnavailable) {
        await _verifyRemovalState();
      }
      return true;
    } on PlatformException catch (e) {
      _reportKeyringFailure('reconcile', key, e);
      return false;
    } on MissingPluginException catch (e) {
      _reportKeyringFailure('reconcile', key, e);
      return false;
    } on FormatException catch (e) {
      _reportCorruptProfileData('reconcile', key, e);
      return false;
    } on FileSystemException catch (e) {
      _reportFileStorageFailure('reconcile', key, e);
      return false;
    }
  }

  /// Moves a replace-marked key's file value, or its absence, into the
  /// keyring. The marker goes before the file. Once the keyring copy is
  /// verified and the marker is gone, a file that cannot be removed is left for
  /// the next launch, and this launch still reads the keyring copy.
  Future<bool> _restoreReplaced(String key, String? fileValue) async {
    if (key == _AccountStorageKey.accounts.storageKey) {
      // Replacing the list can close an existing account even when the new
      // list contains no ids from the keyring copy.
      await _verifyRemovalState();
    }
    if (fileValue == null) {
      await _keyring.delete(key);
      if (await _keyring.read(key) != null) {
        return _unverified('restore', key, 'value-still-present');
      }
    } else {
      await _ensureFlag();
      await _keyring.write(key, fileValue);
      if (await _keyring.read(key) != fileValue) {
        return _unverified('restore', key, 'read-back-mismatch');
      }
    }
    _rememberKeyringRead(key, fileValue);
    if (key == _AccountStorageKey.accounts.storageKey) {
      _rememberKeyringAccountIds(fileValue);
      _accountListState = _accountListState.copyWith(
        replacedListHadNoRemovalState:
            _hasLaunchValue(_removalKey.storageKey) &&
            _launchValue(_removalKey.storageKey) == null,
      );
    }
    await _files.delete(_markerKey(key));
    if (fileValue != null) await _deleteQuietly(_files, key);
    return true;
  }

  /// Removes merge state that no merge in progress owns. A staged key whose
  /// merge marker is gone is finished. A pre-merge copy that no staged merge
  /// uses is never read, so it is deleted when present. If it cannot be
  /// removed, staging overwrites it or refuses to merge when the main value is
  /// absent.
  Future<bool> _clearLeftovers() async {
    for (final storageKey in _storedKeys) {
      final key = storageKey.storageKey;
      try {
        final staged = await _files.read(_stagedKey(key)) != null;
        final merging = await _markerKind(key) == _mergeKind;
        if (merging) continue;
        final preMergeKey = _preMergeKey(key);
        if (await _keyring.containsKey(preMergeKey)) {
          await _keyring.delete(preMergeKey);
          if (await _keyring.containsKey(preMergeKey)) {
            _unverified('leftover cleanup', key, 'value-still-present');
            _forgetEmptyKeyringReads();
            return false;
          }
        }
        if (staged && !await _deleteStagedFile(key)) {
          _forgetEmptyKeyringReads();
          return false;
        }
      } on PlatformException catch (e) {
        _reportKeyringFailure('leftover', key, e);
        _forgetEmptyKeyringReads();
        return false;
      } on MissingPluginException catch (e) {
        _reportKeyringFailure('leftover', key, e);
        _forgetEmptyKeyringReads();
        return false;
      } on FormatException catch (e) {
        _reportCorruptProfileData('leftover', key, e);
        _forgetEmptyKeyringReads();
        return false;
      } on FileSystemException catch (e) {
        _reportFileStorageFailure('leftover', key, e);
        // A cached null here would hide a legacy file value, so drop it.
        _forgetEmptyKeyringReads();
        return false;
      }
    }
    return true;
  }

  /// Keeps the key's current keyring value as the pre-merge copy, and records
  /// the merge as staged. The main keyring value is not written here. Returns
  /// false if the copy cannot be verified.
  Future<bool> _stageMerge(String key) async {
    final main = await _readKeyring(key);
    if (key == _removalKey.storageKey) _removalMergeBaseVerified = true;
    final preMerge = _preMergeKey(key);
    if (main == null) {
      if (await _keyring.containsKey(preMerge)) {
        await _keyring.delete(preMerge);
        if (await _keyring.containsKey(preMerge)) {
          return _unverified('stage merge', key, 'value-still-present');
        }
      }
    } else {
      await _ensureFlag();
      await _keyring.write(preMerge, main);
      if (await _keyring.read(preMerge) != main) {
        return _unverified('stage merge', key, 'read-back-mismatch');
      }
    }
    await _files.write(_stagedKey(key), key);
    return true;
  }

  /// Combines a merge-marked file value with the keyring copy, then follows the
  /// replace path's order. Once the merge is staged, every attempt uses the
  /// pre-merge copy as the keyring side, never the main keyring value, so a rerun
  /// gives the same result.
  Future<bool> _restoreMerged(
    _AccountStorageKey storageKey,
    String? fileValue,
  ) async {
    final key = storageKey.storageKey;
    final staged = await _files.read(_stagedKey(key)) != null;
    if (!staged && !await _stageMerge(key)) return false;
    final keyringSide = await _keyring.read(_preMergeKey(key));
    if (storageKey == _AccountStorageKey.accounts) {
      _rememberKeyringAccountIds(keyringSide);
      await _verifyRemovalState();
    }
    final combined = _combine(storageKey, fileValue, keyringSide);
    if (storageKey == _removalKey) {
      _rememberKeyringRead(key, keyringSide);
      // The staged snapshot and file together remain the verified removal
      // state even if committing their union to the main keyring entry fails.
      _rememberVerifiedRemovalState(combined);
    }
    if (combined != null) {
      await _ensureFlag();
      await _keyring.write(key, combined);
      if (await _keyring.read(key) != combined) {
        return _unverified('merge', key, 'read-back-mismatch');
      }
    } else {
      // An earlier attempt may have left its value in the keyring, so it is
      // removed before the marker clears.
      await _keyring.delete(key);
      if (await _keyring.read(key) != null) {
        return _unverified('merge clear', key, 'value-still-present');
      }
    }
    if (storageKey == _AccountStorageKey.accounts) {
      _rememberKeyringAccountIds(combined);
    }
    await _files.delete(_markerKey(key));
    _rememberKeyringRead(key, combined);
    if (fileValue != null) await _deleteQuietly(_files, key);
    if (!await _deleteQuietly(_keyring, _preMergeKey(key))) {
      // The main value is committed. Keep its verified read for this launch;
      // the failed cleanup disables keyring use and the next launch retries it.
      return true;
    }
    if (!await _deleteStagedFile(key)) {
      // The merged value is verified, so it remains authoritative this launch
      // even though the leftover stage prevents reconciliation from finishing.
      if (storageKey == _removalKey) {
        _rememberVerifiedRemovalState(combined);
      } else {
        _setLaunchValue(
          key,
          combined,
          keyringBacked: storageKey == _AccountStorageKey.accounts,
        );
      }
      return false;
    }
    return true;
  }

  /// Confirms the full removal state before startup serves accounts.
  Future<void> _verifyRemovalState() async {
    if (_removalStateVerified) return;
    _accountListState = _accountListState.copyWith(
      removalStateUnavailable: true,
    );
    final key = _removalKey.storageKey;
    final marker = await _markerKind(key);
    final fileValue = await _files.read(key);
    final staged = await _files.read(_stagedKey(key)) != null;
    if (staged && marker != _mergeKind) {
      throw const ProfileStateUnavailableException();
    }
    String? removalValue;
    if (marker == _replaceKind) {
      if (fileValue != null) _decodeRemovalFailures(fileValue);
      removalValue = fileValue;
    } else {
      final keyringValue = marker == _mergeKind && staged
          ? await _keyring.read(_preMergeKey(key))
          : await _readKeyring(key);
      if (marker == _mergeKind) {
        // Keep the merge base so fallback mutations cannot erase its intents.
        _rememberKeyringRead(key, keyringValue);
      }
      removalValue = marker == _mergeKind
          ? _combine(_removalKey, fileValue, keyringValue)
          : keyringValue;
      if (removalValue != null) _decodeRemovalFailures(removalValue);
    }
    // A later failure while staging or committing the removal merge must still
    // use the complete state verified before the account list was changed.
    _rememberVerifiedRemovalState(removalValue);
  }

  /// An unmarked file value is stale when the keyring holds a value for the key.
  /// The flag is set before the file is removed, so the keyring copy stays the
  /// authority once the file is gone. Staging has already marked every other
  /// file value, so one with no keyring copy here is a late arrival: it is
  /// marked before it is moved.
  Future<bool> _adoptUnmarked(String key, String fileValue) async {
    final keyringValue = await _readKeyring(key);
    if (keyringValue == null) {
      await _files.write(_markerKey(key), _replaceKind.name);
      return _restoreReplaced(key, fileValue);
    }
    try {
      await _ensureFlag();
    } on FileSystemException catch (e) {
      _reportFileStorageFailure('flag write', _flagKey, e);
      _rememberVerifiedKeyringValue(key, keyringValue);
      return false;
    }
    await _deleteQuietly(_files, key);
    return true;
  }

  /// The value a merge marker leaves behind: the keyring copy and the file
  /// value, combined per key. A missing side yields the other side.
  static String? _combine(
    _AccountStorageKey key,
    String? fileValue,
    String? keyringValue,
  ) {
    if (keyringValue == null) return fileValue;
    if (fileValue == null) return keyringValue;
    return switch (key) {
      _AccountStorageKey.accounts => _mergeAccounts(keyringValue, fileValue),
      _AccountStorageKey.accountsRecovery => fileValue,
      _AccountStorageKey.removalFailures => _mergeRemovalFailures(
        keyringValue,
        fileValue,
      ),
      // currentAccountId: the file value wins.
      _AccountStorageKey.currentAccountId => fileValue,
    };
  }

  /// Every keyring account, then every file account not already listed. For
  /// the same account id the file entry wins.
  static String _mergeAccounts(String keyringJson, String fileJson) {
    final keyring = _decodeAccounts(keyringJson);
    final file = _decodeAccounts(fileJson);
    final fileById = <String, Map<String, dynamic>>{
      for (final account in file) _accountId(account): account,
    };
    final merged = <Map<String, dynamic>>[];
    final seen = <String>{};
    for (final account in keyring) {
      final id = _accountId(account);
      if (seen.add(id)) merged.add(fileById[id] ?? account);
    }
    for (final account in file) {
      final id = _accountId(account);
      if (seen.add(id)) merged.add(fileById[id]!);
    }
    return jsonEncode(merged);
  }

  static List<Map<String, dynamic>> _decodeAccounts(String json) {
    final decoded = jsonDecode(json);
    if (decoded is! List || decoded.any((entry) => entry is! Map)) {
      throw const FormatException('malformed account list');
    }
    final accounts = <Map<String, dynamic>>[];
    for (final entry in decoded) {
      final account = (entry as Map).cast<String, dynamic>();
      _validateAccountFields(account);
      accounts.add(account);
    }
    return accounts;
  }

  static String _accountId(Map<String, dynamic> account) {
    _validateAccountFields(account);
    final serverUrl = account['serverUrl'];
    final userId = account['userId'];
    return '$serverUrl#$userId';
  }

  static String _mergeRemovalFailures(String keyringJson, String fileJson) {
    final ids = {
      ..._decodeRemovalFailures(keyringJson),
      ..._decodeRemovalFailures(fileJson),
    }.toList()..sort();
    return jsonEncode(ids);
  }

  static List<String> _decodeRemovalFailures(String json) {
    final decoded = jsonDecode(json);
    if (decoded is! List ||
        decoded.any((entry) => entry is! String || entry.isEmpty)) {
      throw const FormatException('malformed removal markers');
    }
    return decoded.cast<String>();
  }

  @override
  Future<String?> read(String key) async {
    if (key == _removalKey.storageKey && _removalStateCorrupt) {
      throw const CorruptProfileStateException();
    }
    if (_rollbackUnavailable(key)) {
      throw const ProfileStateUnavailableException();
    }
    if (_hasLaunchValue(key)) return _cachedLaunchValue(key);
    final keyringReady = await _keyringReady();
    if (key == _removalKey.storageKey && _removalStateCorrupt) {
      throw const CorruptProfileStateException();
    }
    if (keyringReady) {
      if (_rollbackUnavailable(key)) {
        throw const ProfileStateUnavailableException();
      }
      try {
        final value = _hasKeyringRead(key)
            ? _keyringRead(key)
            : await _keyring.read(key);
        _rememberKeyringRead(key, value);
        if (key == _AccountStorageKey.accounts.storageKey) {
          _rememberKeyringAccounts(value);
        }
        return value;
      } on PlatformException catch (e) {
        _reportKeyringFailure('read', key, e);
      } on MissingPluginException catch (e) {
        _reportKeyringFailure('read', key, e);
      }
    }
    if (_rollbackUnavailable(key)) {
      throw const ProfileStateUnavailableException();
    }
    if (_hasLaunchValue(key)) return _cachedLaunchValue(key);
    return _readFromFiles(key);
  }

  /// A read while the keyring is not in use for this launch. It never calls the
  /// keyring: an unflagged profile has never held account data there, and a
  /// flagged profile cannot tell an unmarked file copy from a stale one.
  Future<String?> _readFromFiles(String key) async {
    if (_rollbackUnavailable(key)) {
      throw const ProfileStateUnavailableException();
    }
    // The marker decides first, so a flagged profile never opens an unmarked
    // copy it will not serve.
    final _FallbackMarkerKind? kind;
    try {
      kind = await _markerKind(key);
    } on FormatException catch (e) {
      _reportCorruptProfileData('read', key, e);
      throw const ProfileStateUnavailableException();
    }
    final dataKey = _dataKey(key);
    if (dataKey != null) _markerRetryKeys.remove(dataKey);
    final readThisLaunch = _hasKeyringRead(key);
    if (key == _AccountStorageKey.accounts.storageKey &&
        (_accountListState.removalStateUnavailable || _flagged) &&
        kind == _replaceKind) {
      try {
        await _verifyRemovalState();
      } on FormatException catch (e) {
        _reportCorruptProfileData('removal state', _removalKey.storageKey, e);
      } on PlatformException catch (e) {
        _reportKeyringFailure('removal state', _removalKey.storageKey, e);
      } on MissingPluginException catch (e) {
        _reportKeyringFailure('removal state', _removalKey.storageKey, e);
      } on FileSystemException catch (e) {
        _reportFileStorageFailure('removal state', _removalKey.storageKey, e);
      }
    }
    if (key == _AccountStorageKey.accounts.storageKey &&
        _accountListState.removalStateUnavailable) {
      _logFailure(
        'account list unavailable',
        key,
        const ProfileStateUnavailableException(),
      );
      throw const ProfileStateUnavailableException();
    }
    // A launch that serves keyring accounts must know the removal state in
    // full. Without a keyring read or a replace-marked value, it fails closed.
    if (key == _removalKey.storageKey &&
        (_accountListState.servedKeyringAccounts ||
            _accountListState.removalStateUnavailable) &&
        !readThisLaunch &&
        kind != _replaceKind) {
      _logFailure(
        'removal state unavailable',
        key,
        const CorruptProfileStateException(),
      );
      throw const CorruptProfileStateException();
    }
    if (kind != null) {
      final value = await _files.read(key);
      if (key == _removalKey.storageKey &&
          readThisLaunch &&
          kind == _mergeKind) {
        try {
          return _combine(_removalKey, value, _keyringRead(key));
        } on FormatException catch (e) {
          _reportCorruptProfileData('removal state', key, e);
          throw const ProfileStateUnavailableException();
        }
      }
      if (key == _AccountStorageKey.accounts.storageKey) {
        _rememberSharedKeyringAccounts(value);
        _rememberFileAccountList(value, kind);
      }
      return value;
    }
    if (readThisLaunch) {
      final value = _keyringRead(key);
      if (key == _AccountStorageKey.accounts.storageKey) {
        _rememberKeyringAccounts(value);
      }
      return value;
    }
    if (_flagged) {
      _reportSavedAccountsUnavailable();
      return null;
    }
    return _files.read(key);
  }

  @override
  Future<void> write(String key, String value) async {
    if (await _keyringReady()) {
      try {
        await _ensureFlag();
      } on FileSystemException catch (e) {
        _reportFileStorageFailure('flag write', key, e);
        _disableKeyring(notice: null);
      }
      if (_keyringActive) {
        var stored = false;
        try {
          await _keyring.write(key, value);
          if (await _keyring.read(key) == value) {
            stored = true;
          } else {
            _unverified('write', key, 'read-back-mismatch');
            _disableKeyring(
              operation: 'write',
              key: key,
              error: StateError('read-back-mismatch'),
            );
          }
        } on PlatformException catch (e) {
          _reportKeyringFailure('write', key, e);
        } on MissingPluginException catch (e) {
          _reportKeyringFailure('write', key, e);
        }
        if (stored) {
          _setLaunchValue(key, value, keyringBacked: true);
          if (key == _AccountStorageKey.accounts.storageKey) {
            _rememberKeyringAccounts(value);
          }
          // The keyring holds the value, so a stale file copy that cannot be
          // removed here is removed by the next launch.
          await _deleteQuietly(_files, key);
          return;
        }
      }
    }
    await _writeToFiles(key, value);
    _reportUsingFileStorage();
  }

  @override
  Future<void> delete(String key) async {
    if (await _keyringReady()) {
      // The file copy goes first. If it cannot be removed, the keyring copy is
      // left as it was and no unmarked file is left without one.
      final previousMarker = await _markerKind(key);
      final previous = await _files.read(key);
      await _files.delete(key);
      var deleted = false;
      try {
        await _keyring.delete(key);
        if (await _keyring.read(key) == null) {
          deleted = true;
        } else {
          _unverified('delete', key, 'value-still-present');
          _disableKeyring(
            operation: 'delete',
            key: key,
            error: StateError('value-still-present'),
          );
        }
      } on PlatformException catch (e) {
        _reportKeyringFailure('delete', key, e);
      } on MissingPluginException catch (e) {
        _reportKeyringFailure('delete', key, e);
      }
      if (deleted) {
        _setLaunchValue(key, null);
        _rememberKeyringRead(key, null);
        if (key == _AccountStorageKey.accounts.storageKey) {
          _accountListState = _accountListState.copyWith(
            servedKeyringAccounts: false,
            servedPartialList: false,
          );
        }
        return;
      }
      await _removeFromFiles(
        key,
        previous,
        restorePreviousOnFailure: previousMarker != null,
      );
      return;
    }
    await _removeFromFiles(key, await _files.read(key));
  }

  Future<bool> _recoverBeforeFileMutation(String key) async {
    final recovery = await _restoreRollbackForKey(key);
    if (recovery == _RollbackRecovery.unavailable) {
      throw const ProfileStateUnavailableException();
    }
    return recovery == _RollbackRecovery.pending;
  }

  /// A fallback write persists its rollback state before changing the file.
  /// The state becomes committed only after both the value and marker are
  /// written, so a failed restoration can be completed on the next launch.
  Future<void> _writeToFiles(String key, String value) async {
    final rollbackKey = _rollbackKey(key);
    await _recoverBeforeFileMutation(key);
    final previousAuthoritative = await _previousAuthoritativeValue(key);
    _setLaunchValue(key, previousAuthoritative);
    final previousMarker = await _markerKind(key);
    final kind =
        previousMarker ??
        (_flagged && !_hasSuccessfulKeyringRead(key)
            ? _mergeKind
            : _replaceKind);
    _ensureVerifiedRemovalIntentsPreserved(key, previousMarker, value);
    await _forgetStaleStage(key);
    final previousFile = await _files.read(key);
    final pendingRecord = _rollbackRecord(
      previousFile,
      previousMarker,
      committed: false,
    );
    try {
      await _files.write(rollbackKey, pendingRecord);
    } on FileSystemException catch (e) {
      _reportFileStorageFailure('rollback record', key, e);
      rethrow;
    }

    var operation = 'file write';
    try {
      await _files.write(key, value);
      operation = 'marker write';
      await _files.write(_markerKey(key), kind.name);
      operation = 'rollback commit';
      await _files.write(
        rollbackKey,
        _rollbackRecord(previousFile, previousMarker, committed: true),
      );
    } on Object catch (e, stackTrace) {
      _logFailure(operation, key, e);
      final restored = await _restoreFallbackState(
        key,
        previousFile,
        previousMarker,
      );
      if (restored) {
        try {
          await _files.delete(rollbackKey);
        } on Object catch (cleanupError) {
          _reportFileStorageFailure('rollback cleanup', key, cleanupError);
        }
      }
      Error.throwWithStackTrace(e, stackTrace);
    }
    _setLaunchValue(key, value);
    if (key == _AccountStorageKey.accounts.storageKey) {
      _rememberFileAccountList(value, kind);
    }
    try {
      await _files.delete(rollbackKey);
    } on Object catch (e) {
      _reportFileStorageFailure('rollback cleanup', key, e);
    }
  }

  /// A fallback delete: the file change, then its marker. The keyring copy
  /// stays until a launch with a reachable keyring reconciles it. If the marker
  /// cannot be written, the previous file value is restored and the call fails.
  Future<void> _removeFromFiles(
    String key,
    String? previous, {
    bool restorePreviousOnFailure = true,
  }) async {
    final recoveredPending = await _recoverBeforeFileMutation(key);
    final previousAuthoritative = await _previousAuthoritativeValue(key);
    _setLaunchValue(key, previousAuthoritative);
    final previousMarker = await _markerKind(key);
    final kind =
        previousMarker ??
        (_flagged && !_hasSuccessfulKeyringRead(key)
            ? _mergeKind
            : _replaceKind);
    _ensureVerifiedRemovalIntentsPreserved(key, previousMarker, null);
    await _forgetStaleStage(key);

    // A failed restoration can leave the file absent even though the delete
    // call fails. Keep the prior file and marker durable until the fallback
    // change has been verified, so the next launch can finish restoring them.
    final rollbackKey = _rollbackKey(key);
    final previousFile = !restorePreviousOnFailure
        ? null
        : recoveredPending
        ? await _files.read(key)
        : previous;
    final pendingRecord = _rollbackRecord(
      previousFile,
      previousMarker,
      committed: false,
    );
    try {
      await _files.write(rollbackKey, pendingRecord);
    } on FileSystemException catch (e) {
      _reportFileStorageFailure('rollback record', key, e);
      rethrow;
    }

    var operation = 'file delete';
    try {
      await _files.delete(key);
      operation = 'marker write';
      await _files.write(_markerKey(key), kind.name);
      operation = 'rollback commit';
      await _files.write(
        rollbackKey,
        _rollbackRecord(previousFile, previousMarker, committed: true),
      );
    } on Object catch (e, stackTrace) {
      _logFailure(operation, key, e);
      final restored = await _restoreFallbackState(
        key,
        previousFile,
        previousMarker,
      );
      if (restored) {
        try {
          await _files.delete(rollbackKey);
        } on Object catch (cleanupError) {
          _reportFileStorageFailure('rollback cleanup', key, cleanupError);
        }
      }
      Error.throwWithStackTrace(e, stackTrace);
    }
    _setLaunchValue(key, null);
    if (key == _AccountStorageKey.accounts.storageKey) {
      _rememberFileAccountList(null, kind);
    }
    try {
      await _files.delete(rollbackKey);
    } on Object catch (e) {
      _reportFileStorageFailure('rollback cleanup', key, e);
    }
  }

  Future<String?> _previousAuthoritativeValue(String key) async {
    // Preserve what a read can serve; an unmarked file can be stale and read null.
    if (_hasLaunchValue(key)) return _launchValue(key);
    return _readFromFiles(key);
  }

  /// A merge can only preserve keyring removal intents. If this launch has
  /// verified those intents, a fallback update that omits one cannot succeed
  /// until the merge itself has reconciled.
  void _ensureVerifiedRemovalIntentsPreserved(
    String key,
    _FallbackMarkerKind? marker,
    String? nextValue,
  ) {
    if (key != _removalKey.storageKey ||
        marker != _mergeKind ||
        !_hasKeyringRead(key)) {
      return;
    }
    final keyringValue = _keyringRead(key);
    if (keyringValue == null) return;
    final keyringIds = _decodeRemovalFailures(keyringValue).toSet();
    final nextIds = nextValue == null
        ? <String>{}
        : _decodeRemovalFailures(nextValue).toSet();
    if (!nextIds.containsAll(keyringIds)) {
      throw const ProfileStateUnavailableException();
    }
  }

  void _rememberKeyringAccounts(String? value) {
    try {
      _accountListState = _accountListState.copyWith(
        servedKeyringAccounts: _accountIds(
          value,
        ).any(_knownKeyringAccountIds.contains),
        servedPartialList: false,
      );
    } on FormatException catch (error) {
      _reportAccountListPruningFailure(error);
      _accountListState = _accountListState.copyWith(
        servedPartialList: false,
      );
    }
  }

  void _rememberFileAccountList(String? value, _FallbackMarkerKind marker) {
    if (marker != _mergeKind) {
      _accountListState = _accountListState.copyWith(servedPartialList: false);
      return;
    }
    try {
      _accountIds(value);
      _accountListState = _accountListState.copyWith(servedPartialList: true);
    } on FormatException catch (error) {
      _reportAccountListPruningFailure(error);
      _accountListState = _accountListState.copyWith(servedPartialList: false);
    }
  }

  void _rememberKeyringAccountIds(String? value) {
    try {
      _knownKeyringAccountIds
        ..clear()
        ..addAll(_accountIds(value));
    } on FormatException catch (error) {
      _knownKeyringAccountIds.clear();
      _reportAccountListPruningFailure(error);
    }
  }

  bool _sharesKeyringAccount(String? value) =>
      _accountIds(value).any(_knownKeyringAccountIds.contains);

  void _rememberSharedKeyringAccounts(String? value) {
    try {
      if (_sharesKeyringAccount(value)) {
        _accountListState = _accountListState.copyWith(
          servedKeyringAccounts: true,
        );
      }
    } on FormatException catch (error) {
      _reportAccountListPruningFailure(error);
    }
  }

  void _reportAccountListPruningFailure(FormatException error) {
    _logFailure('account list read', 'accounts', error);
    onFallback?.call(KeyringFallbackNotice.corruptProfileData);
  }

  static Set<String> _accountIds(String? value) {
    if (value == null) return {};
    final decoded = jsonDecode(value);
    if (decoded is! List) throw const FormatException('malformed account list');
    return decoded.map((entry) {
      if (entry is! Map) throw const FormatException('malformed account entry');
      return Account.fromJson(entry.cast<String, dynamic>()).id;
    }).toSet();
  }

  /// A marker created where none existed means no merge is in progress. A
  /// staged record left by a finished merge is then stale, so it is removed
  /// before the marker, and a later launch does not reuse its pre-merge copy.
  Future<void> _forgetStaleStage(String key) async {
    if (await _markerKind(key) == null) {
      await _files.delete(_stagedKey(key));
    }
  }

  Future<bool> _restoreFile(String key, String? previous) async {
    try {
      if (previous == null) {
        await _files.delete(key);
      } else {
        await _files.write(key, previous);
      }
      return true;
    } on Object catch (e) {
      _reportFileStorageFailure('restore', key, e);
      return false;
    }
  }

  Future<bool> _restoreFallbackState(
    String key,
    String? previousFile,
    _FallbackMarkerKind? previousMarker,
  ) async {
    if (!await _restoreFile(key, previousFile)) return false;
    try {
      if (previousMarker == null) {
        await _files.delete(_markerKey(key));
      } else {
        await _files.write(_markerKey(key), previousMarker.name);
      }
      return true;
    } on Object catch (e) {
      _reportFileStorageFailure('marker restore', key, e);
      return false;
    }
  }

  Future<bool> _deleteStagedFile(String key) async {
    final stagedKey = _stagedKey(key);
    try {
      await _files.delete(stagedKey);
      if (await _files.read(stagedKey) != null) {
        _unverified('staged cleanup', stagedKey, 'value-still-present');
        _reportFileStorageFailure(
          'staged cleanup',
          stagedKey,
          FileSystemException('staged file remains', stagedKey),
        );
        return false;
      }
      return true;
    } on FileSystemException catch (e) {
      _reportFileStorageFailure('staged cleanup', stagedKey, e);
      return false;
    }
  }

  /// Performs best-effort cleanup. Returns false when a keyring delete fails.
  Future<bool> _deleteQuietly(SecureKeyValueStore store, String key) async {
    try {
      await store.delete(key);
      if (identical(store, _keyring) && await store.read(key) != null) {
        _unverified('cleanup', key, 'value-still-present');
        _disableKeyring(
          operation: 'cleanup',
          key: key,
          error: StateError('value-still-present'),
        );
        return false;
      }
    } on PlatformException catch (e) {
      if (identical(store, _keyring)) {
        _reportKeyringFailure('cleanup', key, e);
        return false;
      } else {
        _logFailure('cleanup', key, e);
      }
    } on MissingPluginException catch (e) {
      if (identical(store, _keyring)) {
        _reportKeyringFailure('cleanup', key, e);
        return false;
      } else {
        _logFailure('cleanup', key, e);
      }
    } on FileSystemException catch (e) {
      if (identical(store, _keyring)) rethrow;
      _reportFileStorageFailure('cleanup', key, e);
    }
    return true;
  }
}

class Account {
  final String serverUrl;
  final String token;
  final String userId;
  final String displayName;

  Account({
    required this.serverUrl,
    required this.token,
    required this.userId,
    required this.displayName,
  }) {
    registerSecret(token);
  }

  String get id => '$serverUrl#$userId';

  Map<String, dynamic> toJson() => {
    'serverUrl': serverUrl,
    'token': token,
    'userId': userId,
    'displayName': displayName,
  };

  factory Account.fromJson(Map<String, dynamic> json) {
    _validateAccountFields(json);
    return Account(
      serverUrl: json['serverUrl'] as String,
      token: json['token'] as String,
      userId: json['userId'] as String,
      displayName: json['displayName'] as String,
    );
  }

  Account copyWith({String? token}) => Account(
    serverUrl: serverUrl,
    token: token ?? this.token,
    userId: userId,
    displayName: displayName,
  );
}

void _validateAccountFields(Map<String, dynamic> json) {
  if (json['serverUrl'] is! String ||
      json['token'] is! String ||
      json['userId'] is! String ||
      json['displayName'] is! String) {
    throw const FormatException('malformed account entry');
  }
}

String _formatAccountStorageError(Object error) => switch (error) {
  FormatException(:final offset) =>
    'FormatException at offset ${offset ?? 'unknown'}',
  _ => '${error.runtimeType}',
};

class AccountStore {
  static const _key = _AccountStorageKey.accounts;
  static const _recoveryKey = _AccountStorageKey.accountsRecovery;
  static const _removalFailuresKey = _AccountStorageKey.removalFailures;
  static final _removalMarkerLocks = Expando<_RemovalMarkerLock>();
  final SecureKeyValueStore _storage;
  final _RemovalMarkerLock _removalMarkerLock;

  AccountStore(this._storage) : _removalMarkerLock = _lockFor(_storage);

  /// Only a Linux cold-outage file list can be partial. Pruning it is a
  /// merge-marker delete: file-only expired accounts stay removed, while a
  /// same-id keyring account is restored with its keyring token.
  bool get shouldPruneExpiredAccounts => _storage.shouldPruneExpiredAccounts;

  static _RemovalMarkerLock _lockFor(SecureKeyValueStore storage) {
    final existing = _removalMarkerLocks[storage];
    if (existing != null) return existing;
    final created = _RemovalMarkerLock();
    _removalMarkerLocks[storage] = created;
    return created;
  }

  Future<List<Account>> load() async {
    final raw = await _storage.read(_key.storageKey);
    if (raw == null) return [];
    try {
      return (jsonDecode(raw) as List)
          .map((e) => Account.fromJson((e as Map).cast<String, dynamic>()))
          .toList();
    } on FormatException catch (e) {
      await _preserveCorruptAccountList(raw, e);
    } on TypeError catch (e) {
      await _preserveCorruptAccountList(raw, e);
    }
  }

  Future<Never> _preserveCorruptAccountList(String raw, Object error) async {
    debugPrint(
      'AccountStore.load found corrupt account data: '
      '${_formatAccountStorageError(error)}',
    );
    await _storage.write(_recoveryKey.storageKey, raw);
    throw const CorruptProfileStateException(blocksSignIn: false);
  }

  Future<void> save(List<Account> accounts) => _storage.write(
    _key.storageKey,
    jsonEncode(accounts.map((a) => a.toJson()).toList()),
  );

  /// Returns account ids with a pending or failed removal intent. A malformed
  /// marker fails closed so startup cannot reopen an account whose removal
  /// state is unknown.
  Future<Set<String>> loadRemovalFailures() =>
      _removalMarkerLock.run(_readRemovalFailures);

  Future<Set<String>> _readRemovalFailures() async {
    final raw = await _storage.read(_removalFailuresKey.storageKey);
    if (raw == null) return <String>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List ||
          decoded.any((entry) => entry is! String || entry.isEmpty)) {
        throw const FormatException();
      }
      return decoded.cast<String>().toSet();
    } on FormatException catch (e) {
      debugPrint(
        'AccountStore.loadRemovalFailures failed: '
        '${_formatAccountStorageError(e)}',
      );
      throw const CorruptProfileStateException();
    }
  }

  /// Durably records a removal intent. It remains set if the purge fails so a
  /// reconstructed lifecycle keeps the account closed until a retry succeeds.
  Future<void> markRemovalFailed(String accountId) async {
    if (accountId.isEmpty) throw ArgumentError.value(accountId, 'accountId');
    await _removalMarkerLock.run(() async {
      final ids = await _readRemovalFailures()
        ..add(accountId);
      final sorted = ids.toList()..sort();
      await _storage.write(_removalFailuresKey.storageKey, jsonEncode(sorted));
    });
  }

  Future<void> clearRemovalFailed(String accountId) async {
    if (accountId.isEmpty) throw ArgumentError.value(accountId, 'accountId');
    await _removalMarkerLock.run(() async {
      final ids = await _readRemovalFailures()
        ..remove(accountId);
      if (ids.isEmpty) {
        await _storage.delete(_removalFailuresKey.storageKey);
        return;
      }
      final sorted = ids.toList()..sort();
      await _storage.write(_removalFailuresKey.storageKey, jsonEncode(sorted));
    });
  }

  static const _currentKey = _AccountStorageKey.currentAccountId;

  Future<String?> readCurrentId() => _storage.read(_currentKey.storageKey);

  Future<void> writeCurrentId(String? id) => id == null
      ? _storage.delete(_currentKey.storageKey)
      : _storage.write(_currentKey.storageKey, id);
}

class _RemovalMarkerLock {
  Future<void> _tail = Future<void>.value();

  Future<T> run<T>(Future<T> Function() operation) {
    final previous = _tail;
    final done = Completer<void>();
    _tail = done.future;
    return previous.then((_) async {
      try {
        return await operation();
      } finally {
        done.complete();
      }
    });
  }
}
