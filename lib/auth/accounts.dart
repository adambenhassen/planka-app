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
/// On the first use in a launch, file values for [storedKeys] move into the
/// keyring. A file is deleted only after its value reads back equal in the
/// keyring. When both hold a key, the keyring value wins and a differing file
/// is left in place. A failed keyring call switches the rest of the launch to
/// the file store.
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

  LinuxKeyringStore({
    required SecureKeyValueStore keyring,
    required SecureKeyValueStore files,
  }) : _keyring = keyring,
       _files = files;

  Future<bool> _keyringReady() async {
    await (_migration ??= _migrate());
    return _keyringActive;
  }

  Future<void> _migrate() async {
    _keyringActive = await _moveFileValuesIntoKeyring();
  }

  /// Returns false, leaving the failed key's file in place, at the first
  /// keyring failure or read-back mismatch.
  Future<bool> _moveFileValuesIntoKeyring() async {
    for (final key in storedKeys) {
      // Only a write from this step may be undone. The keyring held nothing
      // for the key before it, so removing that write cannot lose a value.
      var wrote = false;
      try {
        final fileValue = await _files.read(key);
        if (fileValue == null) continue;
        final keyringValue = await _keyring.read(key);
        if (keyringValue != null) {
          if (keyringValue == fileValue) await _files.delete(key);
          continue;
        }
        wrote = true;
        await _keyring.write(key, fileValue);
        if (await _keyring.read(key) != fileValue) {
          await _forgetKeyringCopy(key);
          return false;
        }
        await _files.delete(key);
      } catch (_) {
        if (wrote) await _forgetKeyringCopy(key);
        return false;
      }
    }
    return true;
  }

  @override
  Future<String?> read(String key) async {
    if (await _keyringReady()) {
      try {
        return await _keyring.read(key);
      } catch (_) {
        _keyringActive = false;
      }
    }
    final fileValue = await _files.read(key);
    if (fileValue != null) return fileValue;
    // A key moved earlier in this launch lives only in the keyring.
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
        await _forgetFileCopy(key);
        return;
      } catch (_) {
        _keyringActive = false;
      }
    }
    await _files.write(key, value);
    await _forgetKeyringCopy(key);
  }

  @override
  Future<void> delete(String key) async {
    if (await _keyringReady()) {
      try {
        await _keyring.delete(key);
      } catch (_) {
        _keyringActive = false;
      }
    }
    await _files.delete(key);
    if (!_keyringActive) await _forgetKeyringCopy(key);
  }

  // Best effort: a keyring copy left behind would win over the file on the
  // next launch, so remove it when the file store takes over the key.
  Future<void> _forgetKeyringCopy(String key) async {
    try {
      await _keyring.delete(key);
    } catch (_) {}
  }

  Future<void> _forgetFileCopy(String key) async {
    try {
      await _files.delete(key);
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
