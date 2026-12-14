import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../security_redaction.dart';

/// Minimal secure-storage surface so tests can inject an in-memory fake.
abstract class SecureKeyValueStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

class FlutterSecureKeyValueStore implements SecureKeyValueStore {
  final FlutterSecureStorage _storage;
  const FlutterSecureKeyValueStore([
    this._storage = const FlutterSecureStorage(),
  ]);

  @override
  Future<String?> read(String key) => _storage.read(key: key);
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
class FileKeyValueStore implements SecureKeyValueStore {
  final Directory _dir;
  FileKeyValueStore(this._dir);

  File _fileFor(String key) => File('${_dir.path}/$key');

  @override
  Future<String?> read(String key) async {
    final f = _fileFor(key);
    return f.existsSync() ? f.readAsString() : null;
  }

  @override
  Future<void> write(String key, String value) async {
    await _dir.create(recursive: true);
    _restrict(_dir.path, '700');
    final f = _fileFor(key);
    await f.writeAsString(value);
    _restrict(f.path, '600');
  }

  @override
  Future<void> delete(String key) async {
    final f = _fileFor(key);
    if (f.existsSync()) await f.delete();
  }

  // ponytail: Dart's stdlib has no chmod, so shell out. Best-effort — a failure
  // just leaves default perms, it must not crash session restore. No-op on
  // Windows (different permission model).
  void _restrict(String path, String mode) {
    if (Platform.isWindows) return;
    try {
      Process.runSync('chmod', [mode, path]);
    } catch (_) {}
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

/// Desktop store for a process with no home directory. It reads nothing and
/// writes nothing: no fallback location is ever touched, and saving fails with
/// [AccountStorageUnavailableException] so no account is kept in memory.
class NoHomeKeyValueStore implements SecureKeyValueStore {
  const NoHomeKeyValueStore();

  @override
  Future<String?> read(String key) async => null;
  @override
  Future<void> write(String key, String value) async =>
      throw const AccountStorageUnavailableException();
  @override
  Future<void> delete(String key) async {}
}

/// Linux desktop store. Values live in the Secret Service keyring when one is
/// reachable, and in the owner-only file store otherwise.
///
/// The keyring is authoritative for a key unless the file store holds a
/// fallback marker for it. A fallback write or delete stores its file change,
/// then records the marker, so the keyring copy is ignored until a launch with a
/// reachable keyring reconciles the key. Markers hold key names only.
///
/// Each launch with a reachable keyring reconciles before reading. A marked
/// file value moves into the keyring and is deleted only after it reads back
/// equal. An unmarked file value is an upgrade when the keyring holds nothing
/// for the key and stale otherwise. A failed step keeps the file and its marker,
/// and the launch uses the file store.
class LinuxKeyringStore implements SecureKeyValueStore {
  /// Every key [AccountStore] writes.
  static const storedKeys = [
    'accounts',
    'accountRemovalFailures',
    'currentAccountId',
  ];

  final SecureKeyValueStore _keyring;
  final SecureKeyValueStore _files;
  Future<void>? _migration;
  var _keyringActive = false;

  /// Values this launch wrote or removed. Reads return them first, so a launch
  /// sees its own changes even when the keyring cannot confirm them.
  final _launchValues = <String, String?>{};

  LinuxKeyringStore({
    required SecureKeyValueStore keyring,
    required SecureKeyValueStore files,
  }) : _keyring = keyring,
       _files = files;

  static String _markerKey(String key) => 'fallback.$key';

  Future<bool> _keyringReady() async {
    await (_migration ??= _migrate());
    return _keyringActive;
  }

  Future<void> _migrate() async {
    _keyringActive = await _reconcile();
  }

  /// Returns false at the first failed step. The file and marker for that key
  /// stay, and the launch uses the file store.
  Future<bool> _reconcile() async {
    for (final key in storedKeys) {
      try {
        final marked = await _files.read(_markerKey(key)) != null;
        final fileValue = await _files.read(key);
        if (marked) {
          if (!await _restoreMarked(key, fileValue)) return false;
        } else if (fileValue != null) {
          if (!await _adoptUnmarked(key, fileValue)) return false;
        }
      } catch (_) {
        return false;
      }
    }
    return true;
  }

  /// Moves a marked key's file value, or its absence, into the keyring. The
  /// marker goes before the file, so a failure after the keyring check leaves
  /// the file in place with its marker.
  Future<bool> _restoreMarked(String key, String? fileValue) async {
    if (fileValue == null) {
      await _keyring.delete(key);
      if (await _keyring.read(key) != null) return false;
    } else {
      await _keyring.write(key, fileValue);
      if (await _keyring.read(key) != fileValue) return false;
    }
    await _files.delete(_markerKey(key));
    if (fileValue != null) await _files.delete(key);
    _launchValues[key] = fileValue;
    return true;
  }

  /// An unmarked file value is stale when the keyring holds a value for the key,
  /// and an upgrade otherwise. A failed keyring read leaves the file unmarked:
  /// nothing was read or written, and a later launch can decide. A failed
  /// upgrade write leaves a marker, so the file keeps its value.
  Future<bool> _adoptUnmarked(String key, String fileValue) async {
    final String? keyringValue;
    try {
      keyringValue = await _keyring.read(key);
    } catch (_) {
      return false;
    }
    if (keyringValue != null) {
      _launchValues[key] = keyringValue;
      await _deleteQuietly(_files, key);
      return true;
    }
    var keyringWritten = false;
    try {
      keyringWritten = true;
      await _keyring.write(key, fileValue);
      if (await _keyring.read(key) == fileValue) {
        await _deleteQuietly(_files, key);
        _launchValues[key] = fileValue;
        return true;
      }
    } catch (_) {}
    try {
      await _files.write(_markerKey(key), key);
    } catch (_) {
      // Without a marker the keyring copy would win next launch. Remove only
      // a copy this step wrote.
      if (keyringWritten) await _deleteQuietly(_keyring, key);
    }
    return false;
  }

  @override
  Future<String?> read(String key) async {
    if (_launchValues.containsKey(key)) return _launchValues[key];
    if (await _keyringReady()) {
      try {
        return await _keyring.read(key);
      } catch (_) {
        _keyringActive = false;
      }
    }
    final fileValue = await _files.read(key);
    if (fileValue != null || await _files.read(_markerKey(key)) != null) {
      return fileValue;
    }
    // Unmarked and absent from the file store, so the keyring still decides.
    try {
      return await _keyring.read(key);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> write(String key, String value) async {
    if (await _keyringReady()) {
      try {
        await _keyring.write(key, value);
        _launchValues[key] = value;
        // The keyring holds the value, so a stale file copy that cannot be
        // removed here is removed by the next launch.
        await _deleteQuietly(_files, key);
        return;
      } catch (_) {
        _keyringActive = false;
      }
    }
    await _writeToFiles(key, value);
  }

  @override
  Future<void> delete(String key) async {
    if (await _keyringReady()) {
      // The file copy goes first. If it cannot be removed, the keyring copy is
      // left as it was and no unmarked file is left without one.
      await _files.delete(key);
      try {
        await _keyring.delete(key);
        _launchValues[key] = null;
        return;
      } catch (_) {
        _keyringActive = false;
      }
    }
    await _removeFromFiles(key);
  }

  /// A fallback write: the file change first, then its marker. Either failing
  /// fails the call.
  Future<void> _writeToFiles(String key, String value) async {
    await _files.write(key, value);
    _launchValues[key] = value;
    await _files.write(_markerKey(key), key);
  }

  /// A fallback delete: the file change first, then its marker. The keyring
  /// copy stays until a launch with a reachable keyring reconciles it.
  Future<void> _removeFromFiles(String key) async {
    await _files.delete(key);
    _launchValues[key] = null;
    await _files.write(_markerKey(key), key);
  }

  static Future<void> _deleteQuietly(
    SecureKeyValueStore store,
    String key,
  ) async {
    try {
      await store.delete(key);
    } catch (_) {}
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

  factory Account.fromJson(Map<String, dynamic> json) => Account(
    serverUrl: json['serverUrl'] as String,
    token: json['token'] as String,
    userId: json['userId'] as String,
    displayName: json['displayName'] as String,
  );

  Account copyWith({String? token}) => Account(
    serverUrl: serverUrl,
    token: token ?? this.token,
    userId: userId,
    displayName: displayName,
  );
}

class AccountStore {
  static const _key = 'accounts';
  static const _removalFailuresKey = 'accountRemovalFailures';
  static final _removalMarkerLocks = Expando<_RemovalMarkerLock>();
  final SecureKeyValueStore _storage;
  final _RemovalMarkerLock _removalMarkerLock;

  AccountStore(this._storage) : _removalMarkerLock = _lockFor(_storage);

  static _RemovalMarkerLock _lockFor(SecureKeyValueStore storage) {
    final existing = _removalMarkerLocks[storage];
    if (existing != null) return existing;
    final created = _RemovalMarkerLock();
    _removalMarkerLocks[storage] = created;
    return created;
  }

  Future<List<Account>> load() async {
    final raw = await _storage.read(_key);
    if (raw == null) return [];
    try {
      return (jsonDecode(raw) as List)
          .map((e) => Account.fromJson((e as Map).cast<String, dynamic>()))
          .toList();
    } catch (e) {
      // Corrupt or schema-evolved storage must not crash app start (this runs
      // during boot via session restore): treat it as no saved accounts and
      // let the user re-authenticate. Log it — a decrypt failure here is a
      // silent forced-relogin, indistinguishable from "no saved accounts"
      // without this line.
      debugPrint(
        'AccountStore.load failed, treating as no accounts: ${redactDiagnostic(e)}',
      );
      return [];
    }
  }

  Future<void> save(List<Account> accounts) => _storage.write(
    _key,
    jsonEncode(accounts.map((a) => a.toJson()).toList()),
  );

  /// Returns account ids with a pending or failed removal intent. A malformed
  /// marker fails closed so startup cannot reopen an account whose removal
  /// state is unknown.
  Future<Set<String>> loadRemovalFailures() =>
      _removalMarkerLock.run(_readRemovalFailures);

  Future<Set<String>> _readRemovalFailures() async {
    final raw = await _storage.read(_removalFailuresKey);
    if (raw == null) return <String>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List ||
          decoded.any((entry) => entry is! String || entry.isEmpty)) {
        throw const FormatException();
      }
      return decoded.cast<String>().toSet();
    } catch (e) {
      debugPrint(
        'AccountStore.loadRemovalFailures failed: ${redactDiagnostic(e)}',
      );
      throw StateError('Account removal state unavailable');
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
      await _storage.write(_removalFailuresKey, jsonEncode(sorted));
    });
  }

  Future<void> clearRemovalFailed(String accountId) async {
    if (accountId.isEmpty) throw ArgumentError.value(accountId, 'accountId');
    await _removalMarkerLock.run(() async {
      final ids = await _readRemovalFailures()
        ..remove(accountId);
      if (ids.isEmpty) {
        await _storage.delete(_removalFailuresKey);
        return;
      }
      final sorted = ids.toList()..sort();
      await _storage.write(_removalFailuresKey, jsonEncode(sorted));
    });
  }

  static const _currentKey = 'currentAccountId';

  Future<String?> readCurrentId() => _storage.read(_currentKey);

  Future<void> writeCurrentId(String? id) => id == null
      ? _storage.delete(_currentKey)
      : _storage.write(_currentKey, id);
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
