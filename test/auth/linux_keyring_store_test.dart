import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:planka_app/api/planka_api.dart';
import 'package:planka_app/auth/accounts.dart';
import 'package:planka_app/auth/auth_providers.dart';
import 'package:planka_app/cache_lifecycle.dart';
import 'package:planka_app/cache_purge.dart';
import 'package:planka_app/state/envelope_cache.dart';

/// In-memory stand-in for the Secret Service. [reachable] false makes every
/// call fail, as it does with no keyring running. [corruptWrites] (or a key in
/// [corruptKeys]) stores a different value than the one written, so a read-back
/// differs. [deletesFail] makes every delete fail.
class _FakeKeyring extends SecureKeyValueStore {
  _FakeKeyring({
    this.reachable = true,
    this.corruptWrites = false,
    this.corruptKeys = const {},
    this.deletesFail = false,
  });

  bool reachable;
  bool corruptWrites;
  final Set<String> corruptKeys;
  bool deletesFail;

  /// Keys whose deletes always fail, while their writes still work.
  final Set<String> undeletableKeys = {};

  /// Keys whose delete succeeds without changing the stored value.
  final Set<String> noOpDeletes = {};

  /// Keys whose delete removes the value, then reports an error.
  final Set<String> deleteThenFailKeys = {};

  /// Keys whose reads always fail.
  final Set<String> unreadableKeys = {};

  /// Keys whose values are not strings and cannot be decoded by read.
  final Set<String> nonStringKeys = {};

  /// Keys whose reads fail until a write replaces their stored value.
  final Set<String> unreadableUntilWrittenKeys = {};

  /// Keys whose reads fail after a successful delete.
  final Set<String> readFailsAfterDelete = {};
  final Set<String> deletedKeys = {};

  /// Keys whose writes always fail.
  final Set<String> unwritableKeys = {};

  /// Every call made to the keyring, as "operation key", in order.
  final List<String> touched = [];
  int writesToFail = 0;

  /// Reads that succeed before every later read fails. Negative means no limit.
  int readsLeft = -1;
  final Map<String, String> data = {};
  void Function(String key)? afterRead;

  void _check() {
    if (!reachable) throw PlatformException(code: 'keyring-unavailable');
  }

  @override
  Future<String?> read(String key) async {
    touched.add('read $key');
    _check();
    if (unreadableKeys.contains(key) ||
        unreadableUntilWrittenKeys.contains(key)) {
      throw PlatformException(code: 'keyring-read-failed');
    }
    if (nonStringKeys.contains(key)) {
      throw const FormatException('keyring value is not a string');
    }
    if (readFailsAfterDelete.contains(key) && deletedKeys.contains(key)) {
      throw PlatformException(code: 'keyring-read-failed-after-delete');
    }
    if (readsLeft == 0) {
      throw PlatformException(code: 'keyring-unavailable');
    }
    if (readsLeft > 0) readsLeft--;
    final value = data[key];
    afterRead?.call(key);
    return value;
  }

  @override
  Future<bool> containsKey(String key) async {
    touched.add('contains $key');
    _check();
    return data.containsKey(key) || nonStringKeys.contains(key);
  }

  @override
  Future<void> write(String key, String value) async {
    touched.add('write $key');
    _check();
    if (unwritableKeys.contains(key)) {
      throw PlatformException(code: 'keyring-write-failed');
    }
    if (writesToFail > 0) {
      writesToFail--;
      throw PlatformException(code: 'keyring-write-failed');
    }
    data[key] = corruptWrites || corruptKeys.contains(key)
        ? '$value-corrupt'
        : value;
    unreadableUntilWrittenKeys.remove(key);
    nonStringKeys.remove(key);
  }

  @override
  Future<void> delete(String key) async {
    touched.add('delete $key');
    _check();
    if (deletesFail || undeletableKeys.contains(key)) {
      throw PlatformException(code: 'keyring-delete-failed');
    }
    if (!noOpDeletes.contains(key)) data.remove(key);
    nonStringKeys.remove(key);
    if (readFailsAfterDelete.contains(key)) deletedKeys.add(key);
    if (deleteThenFailKeys.contains(key)) {
      throw PlatformException(code: 'keyring-delete-failed-after-commit');
    }
  }
}

/// A keyring that answers the launch probe, then fails every write with an
/// error rather than an exception.
class _WriteErrorKeyring extends SecureKeyValueStore {
  const _WriteErrorKeyring();

  @override
  Future<String?> read(String key) async => null;

  @override
  Future<void> write(String key, String value) async =>
      throw StateError('write failed');

  @override
  Future<void> delete(String key) async {}
}

/// The lock state shared by the instances in one test. [holder] is the
/// instance that holds the profile.
class _ProfileLockTable {
  Object? holder;
}

/// A profile lock that one instance holds at a time, as the kernel does across
/// processes.
class _FakeProfileLock implements ProfileLock {
  _FakeProfileLock(this._table);

  final _ProfileLockTable _table;

  @override
  Future<bool> acquire() async {
    if (_table.holder != null && _table.holder != this) return false;
    _table.holder = this;
    return true;
  }

  /// The process exits, and the kernel releases its lock.
  void release() {
    if (_table.holder == this) _table.holder = null;
  }
}

/// A profile lock that cannot be taken for a reason other than another holder.
class _BrokenProfileLock implements ProfileLock {
  @override
  Future<bool> acquire() async => throw StateError('lock unavailable');
}

class _UnlockedProfileLock implements ProfileLock {
  @override
  Future<bool> acquire() async => true;
}

Account _account(String token) => Account(
  serverUrl: 'https://keyring.example',
  token: token,
  userId: 'u1',
  displayName: 'Keyring',
);

/// One app launch: a fresh store over the shared keyring and profile directory.
AccountStore _launch(
  _FakeKeyring keyring,
  Directory dir, {
  KeyringFallbackCallback? onFallback,
}) => AccountStore(
  LinuxKeyringStore(
    keyring: keyring,
    files: FileKeyValueStore(dir),
    onFallback: onFallback,
  ),
);

AccountStore _launchLocked(_FakeKeyring keyring, Directory dir) => AccountStore(
  ProfileLockedStore(
    LinuxKeyringStore(keyring: keyring, files: FileKeyValueStore(dir)),
    _UnlockedProfileLock(),
  ),
);

List<String> _tokens(List<Account> accounts) =>
    accounts.map((a) => a.token).toList();

bool _fileExists(Directory dir, String key) =>
    File('${dir.path}/$key').existsSync();

bool _makeFileUndeletable(Directory dir, File file) {
  if (!Platform.isLinux && !Platform.isMacOS) {
    return false;
  }
  ProcessResult chmod;
  try {
    chmod = Process.runSync('chmod', ['500', dir.path]);
  } on ProcessException {
    return false;
  }
  if (chmod.exitCode != 0) {
    return false;
  }
  addTearDown(() => Process.runSync('chmod', ['700', dir.path]));

  try {
    file.deleteSync();
    return false;
  } on FileSystemException {
    // The test can exercise the denied-deletion path on this runner.
    return true;
  }
}

bool _makeDirectoryWritable(Directory dir) {
  try {
    return Process.runSync('chmod', ['700', dir.path]).exitCode == 0;
  } on ProcessException {
    return false;
  }
}

bool _fileDeletionPermissionsAreEnforced() {
  if (!Platform.isLinux && !Platform.isMacOS) return false;
  final dir = Directory.systemTemp.createTempSync('planka_delete_permission');
  final file = File('${dir.path}/temporary')..writeAsStringSync('stale');
  try {
    final chmod = Process.runSync('chmod', ['500', dir.path]);
    if (chmod.exitCode != 0) return false;
    try {
      file.deleteSync();
      return false;
    } on FileSystemException {
      return true;
    }
  } on ProcessException {
    return false;
  } finally {
    try {
      Process.runSync('chmod', ['700', dir.path]);
    } on ProcessException {
      // The test is skipped if permission changes are unsupported.
    }
    dir.deleteSync(recursive: true);
  }
}

final _canTestUndeletableFiles = _fileDeletionPermissionsAreEnforced();

bool _fileSearchPermissionsAreEnforced() {
  if (!Platform.isLinux && !Platform.isMacOS) return false;
  final dir = Directory.systemTemp.createTempSync('planka_search_permission');
  final file = File('${dir.path}/account-id')
    ..writeAsStringSync('account-id');
  try {
    final chmod = Process.runSync('chmod', ['400', dir.path]);
    if (chmod.exitCode != 0) return false;
    try {
      file.readAsStringSync();
      return false;
    } on FileSystemException {
      return true;
    }
  } on ProcessException {
    return false;
  } finally {
    try {
      Process.runSync('chmod', ['700', dir.path]);
    } on ProcessException {
      // The test is skipped when permissions cannot be restored.
    }
    try {
      dir.deleteSync(recursive: true);
    } on FileSystemException {
      // A runner that cannot restore permissions cannot run this test.
    }
  }
}

final _canTestDeniedDirectorySearch = _fileSearchPermissionsAreEnforced();

/// Name of the file-store marker that records a fallback write for [key].
String _markerKey(String key) => 'fallback.$key';

/// Name of the file-store flag that records a profile whose keyring has held
/// account data.
const _flagFile = 'keyringHeld';

List<String> _fileNames(Directory dir) => dir.existsSync()
    ? dir.listSync().map((entry) => entry.uri.pathSegments.last).toList()
    : <String>[];

Account _userAccount(String userId, String token) => Account(
  serverUrl: 'https://keyring.example',
  token: token,
  userId: userId,
  displayName: userId,
);

/// File store whose marker write truncates the marker file and then fails, as
/// an interrupted write does.
class _TruncatingMarkerFiles
    extends SecureKeyValueStore implements TemporaryFileCleaner {
  _TruncatingMarkerFiles(this._inner, this._dir, this._marker);

  final SecureKeyValueStore _inner;
  final Directory _dir;
  final String _marker;

  @override
  Future<String?> read(String key) => _inner.read(key);

  @override
  Future<void> write(String key, String value) async {
    if (key == _marker) {
      File('${_dir.path}/$key').writeAsStringSync('');
      throw FileSystemException('marker write interrupted', _marker);
    }
    await _inner.write(key, value);
  }

  @override
  Future<void> delete(String key) => _inner.delete(key);

  @override
  Future<void> removeTemporaryFiles() =>
      (_inner as TemporaryFileCleaner).removeTemporaryFiles();
}

/// File store whose [key] read fails exactly on [failureNumber].
class _FailNthFileRead
    extends SecureKeyValueStore implements TemporaryFileCleaner {
  _FailNthFileRead(this._inner, this._key, this._failureNumber);

  final SecureKeyValueStore _inner;
  final String _key;
  final int _failureNumber;
  var _reads = 0;

  @override
  Future<String?> read(String key) async {
    if (key == _key && ++_reads == _failureNumber) {
      throw FileSystemException('file read failed once', key);
    }
    return _inner.read(key);
  }

  @override
  Future<bool> containsKey(String key) => _inner.containsKey(key);

  @override
  Future<void> write(String key, String value) => _inner.write(key, value);

  @override
  Future<void> delete(String key) => _inner.delete(key);

  @override
  Future<void> removeTemporaryFiles() =>
      (_inner as TemporaryFileCleaner).removeTemporaryFiles();
}

/// File store whose writes or deletes fail for the keys it names.
class _FaultyFiles extends SecureKeyValueStore implements TemporaryFileCleaner {
  _FaultyFiles(
    this._inner, {
    this.failRead = const {},
    this.failWrite = const {},
    this.failDelete = const {},
    this.writeFailure,
  });

  final SecureKeyValueStore _inner;
  final Set<String> failRead;
  final Set<String> failWrite;
  final Set<String> failDelete;
  final Object? writeFailure;

  @override
  Future<String?> read(String key) async {
    if (failRead.contains(key)) {
      throw FileSystemException('file read failed', key);
    }
    return _inner.read(key);
  }

  @override
  Future<void> write(String key, String value) async {
    if (failWrite.contains(key)) {
      throw writeFailure ?? FileSystemException('file write failed', key);
    }
    await _inner.write(key, value);
  }

  @override
  Future<void> delete(String key) async {
    if (failDelete.contains(key)) {
      throw FileSystemException('file delete failed', key);
    }
    await _inner.delete(key);
  }

  @override
  Future<void> removeTemporaryFiles() =>
      (_inner as TemporaryFileCleaner).removeTemporaryFiles();
}

/// Fails the data read during reconciliation, after staging has verified the
/// same keyring value for this key.
class _FailReconcileReadAfterKeyringProbe
    extends SecureKeyValueStore implements TemporaryFileCleaner {
  _FailReconcileReadAfterKeyringProbe(
    this._inner,
    this._keyring,
    this._key,
  );

  final SecureKeyValueStore _inner;
  final _FakeKeyring _keyring;
  final String _key;

  @override
  Future<String?> read(String key) async {
    if (key == _key && _keyring.touched.contains('read $key')) {
      throw FileSystemException('reconcile file read failed', key);
    }
    return _inner.read(key);
  }

  @override
  Future<bool> containsKey(String key) => _inner.containsKey(key);

  @override
  Future<void> write(String key, String value) => _inner.write(key, value);

  @override
  Future<void> delete(String key) => _inner.delete(key);

  @override
  Future<void> removeTemporaryFiles() =>
      (_inner as TemporaryFileCleaner).removeTemporaryFiles();
}

/// File store whose marker publication fails and whose second account write
/// fails while trying to restore the previous value.
class _FailMarkerAndRestoreFiles
    extends SecureKeyValueStore implements TemporaryFileCleaner {
  _FailMarkerAndRestoreFiles(
    this._inner,
    this._marker, {
    this.failAccountWriteNumber = 2,
    this.failRollbackRecord = false,
  });

  final SecureKeyValueStore _inner;
  final String _marker;
  final int failAccountWriteNumber;
  final bool failRollbackRecord;
  var _accountWrites = 0;

  @override
  Future<String?> read(String key) => _inner.read(key);

  @override
  Future<void> write(String key, String value) async {
    if (key == 'rollback.accounts' && failRollbackRecord) {
      throw FileSystemException('rollback record write failed', key);
    }
    if (key == _marker) {
      throw FileSystemException('marker write failed', key);
    }
    if (key == 'accounts' && ++_accountWrites == failAccountWriteNumber) {
      throw FileSystemException('restore write failed', key);
    }
    await _inner.write(key, value);
  }

  @override
  Future<void> delete(String key) => _inner.delete(key);

  @override
  Future<void> removeTemporaryFiles() =>
      (_inner as TemporaryFileCleaner).removeTemporaryFiles();
}

/// File store whose first delete of one key fails and later deletes succeed.
class _FailFirstFileDelete
    extends SecureKeyValueStore implements TemporaryFileCleaner {
  _FailFirstFileDelete(this._inner, this._key);

  final SecureKeyValueStore _inner;
  final String _key;
  var _failed = false;

  @override
  Future<String?> read(String key) => _inner.read(key);

  @override
  Future<void> write(String key, String value) => _inner.write(key, value);

  @override
  Future<void> delete(String key) async {
    if (key == _key && !_failed) {
      _failed = true;
      throw FileSystemException('file delete failed once', key);
    }
    await _inner.delete(key);
  }

  @override
  Future<void> removeTemporaryFiles() =>
      (_inner as TemporaryFileCleaner).removeTemporaryFiles();
}

/// File store whose first write to one key fails and later writes succeed.
class _FailFirstFileWrite extends SecureKeyValueStore implements TemporaryFileCleaner {
  _FailFirstFileWrite(this._inner, this._key);

  final SecureKeyValueStore _inner;
  final String _key;
  var _failed = false;

  @override
  Future<String?> read(String key) => _inner.read(key);

  @override
  Future<void> write(String key, String value) async {
    if (key == _key && !_failed) {
      _failed = true;
      throw FileSystemException('file write failed once', key);
    }
    await _inner.write(key, value);
  }

  @override
  Future<void> delete(String key) => _inner.delete(key);

  @override
  Future<void> removeTemporaryFiles() =>
      (_inner as TemporaryFileCleaner).removeTemporaryFiles();
}

/// File store whose selected marker writes and first value restoration fail.
class _FailDeleteMarkerAndFirstRestoreFiles
    extends SecureKeyValueStore implements TemporaryFileCleaner {
  _FailDeleteMarkerAndFirstRestoreFiles(this._inner, this._marker);

  final SecureKeyValueStore _inner;
  final String _marker;
  var _markerWrites = 0;
  var _failedValueWrite = false;

  @override
  Future<String?> read(String key) => _inner.read(key);

  @override
  Future<void> write(String key, String value) async {
    if (key == _marker) {
      _markerWrites++;
      if (_markerWrites == 1 || _markerWrites == 3) {
        throw FileSystemException('marker write failed', key);
      }
    }
    if (key == 'currentAccountId' && !_failedValueWrite) {
      _failedValueWrite = true;
      throw FileSystemException('value restore failed once', key);
    }
    await _inner.write(key, value);
  }

  @override
  Future<void> delete(String key) => _inner.delete(key);

  @override
  Future<void> removeTemporaryFiles() =>
      (_inner as TemporaryFileCleaner).removeTemporaryFiles();
}

class _GatedRemovalIntentFiles
    extends SecureKeyValueStore implements TemporaryFileCleaner {
  _GatedRemovalIntentFiles(this._inner);

  final SecureKeyValueStore _inner;
  final removalIntentWriteStarted = Completer<void>();
  final releaseRemovalIntentWrite = Completer<void>();
  var _gateFirstWrite = true;

  @override
  Future<String?> read(String key) => _inner.read(key);

  @override
  Future<void> write(String key, String value) async {
    if (key == 'accountRemovalFailures' && _gateFirstWrite) {
      _gateFirstWrite = false;
      removalIntentWriteStarted.complete();
      await releaseRemovalIntentWrite.future;
    }
    await _inner.write(key, value);
  }

  @override
  Future<void> delete(String key) => _inner.delete(key);

  @override
  Future<void> removeTemporaryFiles() =>
      (_inner as TemporaryFileCleaner).removeTemporaryFiles();
}

/// Pauses an account-list fallback write after its data reaches disk but
/// before its marker is published.
class _GatedAccountsMarkerFiles
    extends SecureKeyValueStore implements TemporaryFileCleaner {
  _GatedAccountsMarkerFiles(this._inner);

  final SecureKeyValueStore _inner;
  final markerWriteStarted = Completer<void>();
  final releaseMarkerWrite = Completer<void>();
  var _gateFirstWrite = true;

  @override
  Future<String?> read(String key) => _inner.read(key);

  @override
  Future<void> write(String key, String value) async {
    if (key == _markerKey('accounts') && _gateFirstWrite) {
      _gateFirstWrite = false;
      markerWriteStarted.complete();
      await releaseMarkerWrite.future;
    }
    await _inner.write(key, value);
  }

  @override
  Future<void> delete(String key) => _inner.delete(key);

  @override
  Future<void> removeTemporaryFiles() =>
      (_inner as TemporaryFileCleaner).removeTemporaryFiles();
}

class _FailOnceEnvelopeCache extends EnvelopeCache {
  var failNextPurge = true;

  @override
  Future<void> purgeAccount(String accountId) async {
    if (failNextPurge) {
      failNextPurge = false;
      throw StateError('purge failed');
    }
  }
}

class _NoopEnvelopeCache extends EnvelopeCache {
  @override
  Future<void> purgeAccount(String accountId) async {}
}

class _NoopImageCache extends AccountImageCacheManager {
  @override
  Future<void> purgeAccount(String accountId) async {}

  @override
  Future<void> evictDecodedAccount(String accountId) async {}
}

/// Leaves an unmarked stale current ID during startup, then fails publishing
/// the fallback marker after sign-out removes that stale file.
class _StaleCurrentIdRollbackFiles
    extends SecureKeyValueStore implements TemporaryFileCleaner {
  _StaleCurrentIdRollbackFiles(this._inner);

  final SecureKeyValueStore _inner;
  var _failFirstCurrentDelete = true;

  @override
  Future<String?> read(String key) => _inner.read(key);

  @override
  Future<void> write(String key, String value) {
    if (key == _markerKey('currentAccountId')) {
      throw FileSystemException('fallback marker write failed', key);
    }
    return _inner.write(key, value);
  }

  @override
  Future<void> delete(String key) async {
    if (key == 'currentAccountId' && _failFirstCurrentDelete) {
      _failFirstCurrentDelete = false;
      throw FileSystemException('stale file cleanup failed', key);
    }
    await _inner.delete(key);
  }

  @override
  Future<void> removeTemporaryFiles() =>
      (_inner as TemporaryFileCleaner).removeTemporaryFiles();
}

/// File store whose stale temporary file cannot be removed. Reads, writes and
/// deletes work as they do on [FileKeyValueStore].
class _UncleanableTemporaryFiles extends FileKeyValueStore {
  _UncleanableTemporaryFiles(Directory dir) : super(dir);

  @override
  Future<void> removeTemporaryFiles() async =>
      throw const FileSystemException('temporary file cannot be removed');
}

class _FailNextTemporaryCleanup extends FileKeyValueStore {
  _FailNextTemporaryCleanup(super.dir);

  var failNextCleanup = false;

  @override
  Future<void> removeTemporaryFiles() async {
    if (failNextCleanup) {
      failNextCleanup = false;
      throw const FileSystemException('temporary file cannot be removed');
    }
    await super.removeTemporaryFiles();
  }
}

class _FailFirstCurrentIdCleanupFiles extends FileKeyValueStore {
  _FailFirstCurrentIdCleanupFiles(super.dir);

  var _failFirstDelete = true;

  @override
  Future<void> delete(String key) async {
    if (key == 'currentAccountId' && _failFirstDelete) {
      _failFirstDelete = false;
      throw FileSystemException('stale current ID cleanup failed', key);
    }
    await super.delete(key);
  }
}

void main() {
  late Directory dir;

  setUp(() async {
    final root = await Directory.systemTemp.createTemp('planka_linux_keyring');
    addTearDown(() => root.deleteSync(recursive: true));
    dir = Directory('${root.path}/.planka_app');
  });

  group('LinuxKeyringStore', () {
    test(
      'keeps every account value in the keyring when one is reachable',
      () async {
        final keyring = _FakeKeyring();
        final store = _launch(keyring, dir);

        await store.save([_account('keyring-token')]);
        await store.writeCurrentId('https://keyring.example#u1');
        await store.markRemovalFailed('https://gone.example#u2');

        expect(
          keyring.data.keys,
          containsAll([
            'accounts',
            'currentAccountId',
            'accountRemovalFailures',
          ]),
        );
        expect(_fileNames(dir), everyElement(_flagFile));
        expect(_tokens(await store.load()), ['keyring-token']);
        expect(await store.readCurrentId(), 'https://keyring.example#u1');
        expect(await store.loadRemovalFailures(), {'https://gone.example#u2'});

        await store.clearRemovalFailed('https://gone.example#u2');
        expect(await store.loadRemovalFailures(), isEmpty);
      },
    );

    test(
      'a clean keyring restore reuses reads and performs no mutations',
      () async {
        final keyring = _FakeKeyring();
        final account = _userAccount('a', 'a-token');
        final seed = _launch(keyring, dir);
        await seed.save([account]);
        await seed.writeCurrentId(account.id);

        keyring.touched.clear();
        final container = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(_launch(keyring, dir)),
          ],
        );
        addTearDown(container.dispose);
        await container.read(currentAccountProvider.notifier).restore();

        expect(container.read(currentAccountProvider)?.id, account.id);
        for (final key in [
          'accounts',
          'accountRemovalFailures',
          'currentAccountId',
        ]) {
          expect(
            keyring.touched.where((call) => call == 'read $key'),
            hasLength(1),
            reason: '$key is read once after reconciliation',
          );
        }
        expect(
          keyring.touched.where(
            (call) => call.startsWith('write ') || call.startsWith('delete '),
          ),
          isEmpty,
        );
      },
    );

    test(
      'sign-out keeps the keyring ID when its stale file is inaccessible',
      () async {
        final account = _userAccount('a', 'a-token');
        final keyring = _FakeKeyring()
          ..data['accounts'] = jsonEncode([account.toJson()])
          ..data['currentAccountId'] = account.id;
        final files = _FailFirstCurrentIdCleanupFiles(dir);
        await files.write('currentAccountId', account.id);
        final store = AccountStore(
          LinuxKeyringStore(keyring: keyring, files: files),
        );

        expect(_tokens(await store.load()), [account.token]);
        expect(await files.read('currentAccountId'), account.id);
        expect(keyring.data['currentAccountId'], account.id);

        keyring.touched.clear();
        expect(Process.runSync('chmod', ['400', dir.path]).exitCode, 0);
        try {
          await expectLater(
            store.writeCurrentId(null),
            throwsA(isA<FileSystemException>()),
          );
          expect(keyring.data['currentAccountId'], account.id);
          expect(
            keyring.touched.where(
              (call) => call.startsWith('write ') || call.startsWith('delete '),
            ),
            isEmpty,
          );
        } finally {
          expect(Process.runSync('chmod', ['700', dir.path]).exitCode, 0);
        }
      },
      skip: !_canTestDeniedDirectorySearch,
    );

    test(
      'failed cleanup of a keyring copy reports the leftover profile file',
      () async {
        final keyring = _FakeKeyring();
        final innerFiles = FileKeyValueStore(dir);
        final files = _FaultyFiles(
          innerFiles,
          failDelete: {'accounts'},
        );
        final notices = <KeyringFallbackNotice>[];
        final store = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: files,
            onFallback: notices.add,
          ),
        );
        final account = _userAccount('a', 'a-token');
        await store.load();
        final raw = jsonEncode([account.toJson()]);
        await innerFiles.write('accounts', raw);

        await store.save([account]);

        expect(keyring.data['accounts'], raw);
        expect(await innerFiles.read('accounts'), raw);
        expect(
          notices,
          contains(KeyringFallbackNotice.profileStorageUnavailable),
        );
      },
    );

    test('a plugin failure reports when file storage takes over', () async {
      final notices = <KeyringFallbackNotice>[];
      final store = AccountStore(
        LinuxKeyringStore(
          keyring: _FakeKeyring(reachable: false),
          files: FileKeyValueStore(dir),
          onFallback: notices.add,
        ),
      );

      expect(await store.load(), isEmpty);
      expect(notices, contains(KeyringFallbackNotice.usingFileStorage));
    });

    test('a missing keyring plugin uses the file store', () async {
      final notices = <KeyringFallbackNotice>[];
      final store = AccountStore(
        LinuxKeyringStore(
          keyring: const _MissingPluginKeyring(),
          files: FileKeyValueStore(dir),
          onFallback: notices.add,
        ),
      );

      expect(await store.load(), isEmpty);
      expect(notices, contains(KeyringFallbackNotice.usingFileStorage));
    });

    test('best-effort temp cleanup reports its failure to the app', () async {
      final notices = <KeyringFallbackNotice>[];
      dir.createSync(recursive: true);
      File('${dir.path}/accounts.tmp').writeAsStringSync('stale-token');
      final files = FileKeyValueStore(
        dir,
        deleteTemporaryFile: (_) async =>
            throw const FileSystemException('temporary cleanup failed'),
        onFallback: notices.add,
      );

      await files.read('accounts');

      expect(notices, contains(KeyringFallbackNotice.profileStorageUnavailable));
      expect(File('${dir.path}/accounts.tmp').existsSync(), isTrue);
    });

    test('delete read-back failure falls back to a durable file marker', () async {
      final keyring = _FakeKeyring();
      final account = _userAccount('a', 'a-token');
      await _launch(keyring, dir).save([account]);
      final store = LinuxKeyringStore(
        keyring: keyring,
        files: FileKeyValueStore(dir),
      );
      expect(await store.read('accounts'), isNotNull);
      keyring.readFailsAfterDelete.add('accounts');

      await store.delete('accounts');

      expect(await FileKeyValueStore(dir).read(_markerKey('accounts')), 'replace');
      expect(await store.read('accounts'), isNull);
    });

    test('a flagged cold outage reports saved accounts unavailable', () async {
      final keyring = _FakeKeyring();
      await _launch(keyring, dir).save([_userAccount('a', 'a-token')]);
      keyring.reachable = false;
      final logged = _captureDebugPrint();
      final notices = <KeyringFallbackNotice>[];
      final store = AccountStore(
        LinuxKeyringStore(
          keyring: keyring,
          files: FileKeyValueStore(dir),
          onFallback: notices.add,
        ),
      );

      expect(await store.load(), isEmpty);
      expect(notices, contains(KeyringFallbackNotice.savedAccountsUnavailable));
      expect(logged.join('\n'), contains('probe failed for accounts'));
    });

    test(
      'unexpected errors from keyring reads writes and deletes propagate',
      () async {
        final keyring = _UnexpectedErrorKeyring();
        final store = LinuxKeyringStore(
          keyring: keyring,
          files: FileKeyValueStore(dir),
        );
        await store.read('accounts');

        keyring.failReads = true;
        await expectLater(store.read('untracked'), throwsStateError);
        keyring.failReads = false;

        keyring.failWrites = true;
        await expectLater(
          store.write('currentAccountId', 'https://keyring.example#u1'),
          throwsStateError,
        );
        keyring.failWrites = false;

        keyring.failDeletes = true;
        await expectLater(store.delete('currentAccountId'), throwsStateError);
      },
    );

    test(
      'an unknown marker kind fails closed without changing keyring data',
      () async {
        final keyring = _FakeKeyring();
        await _launch(keyring, dir).save([_userAccount('a', 'a-token')]);
        final original = keyring.data['accounts'];
        await FileKeyValueStore(dir).write('accounts', '[]');
        await FileKeyValueStore(dir).write(_markerKey('accounts'), 'corrupt');
        final notices = <KeyringFallbackNotice>[];
        final store = _launch(keyring, dir, onFallback: notices.add);

        await expectLater(
          store.load(),
          throwsA(isA<CorruptProfileStateException>()),
        );

        expect(keyring.data['accounts'], original);
        expect(notices, contains(KeyringFallbackNotice.corruptProfileData));
        expect(notices, isNot(contains(KeyringFallbackNotice.usingFileStorage)));
        expect(await FileKeyValueStore(dir).read('accounts'), '[]');
        expect(
          await FileKeyValueStore(dir).read(_markerKey('accounts')),
          'corrupt',
        );
      },
    );

    test(
      'a corrupt account marker blocks sign-in without changing saved credentials',
      () async {
        final keyring = _FakeKeyring();
        final saved = _userAccount('a', 'saved-token');
        await _launch(keyring, dir).save([saved]);
        final original = keyring.data['accounts'];
        final files = FileKeyValueStore(dir);
        await files.write(
          'accounts',
          jsonEncode([_userAccount('c', 'file-token').toJson()]),
        );
        await files.write(_markerKey('accounts'), 'corrupt');

        late ProviderContainer container;
        final store = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: files,
            onFallback: (notice) => container
                .read(keyringFallbackNoticeProvider.notifier)
                .report(notice),
          ),
        );
        container = ProviderContainer(
          overrides: [accountStoreProvider.overrideWithValue(store)],
        );
        addTearDown(container.dispose);

        expect(await container.read(accountsProvider.future), isEmpty);
        expect(container.read(signInBlockedProvider), isTrue);
        expect(
          container.read(keyringFallbackNoticeProvider),
          contains(KeyringFallbackNotice.signInBlocked),
        );
        await expectLater(
          container.read(accountsProvider.notifier).upsert(
            _userAccount('new', 'new-token'),
          ),
          throwsA(isA<CorruptProfileStateException>()),
        );
        expect(keyring.data['accounts'], original);
        expect(await files.read('accounts'), contains('file-token'));
        expect(await files.read(_markerKey('accounts')), 'corrupt');
      },
    );

    test(
      'an unreadable removal rollback keeps a pending account closed',
      () async {
        final keyring = _FakeKeyring();
        final account = _userAccount('a', 'a-token');
        final seed = _launch(keyring, dir);
        await seed.save([account]);
        await seed.markRemovalFailed(account.id);
        await seed.writeCurrentId(account.id);
        final inner = FileKeyValueStore(dir);
        await inner.write('currentAccountId', account.id);
        await inner.write(_markerKey('currentAccountId'), 'replace');
        final files = _FaultyFiles(
          inner,
          failRead: {'rollback.accountRemovalFailures'},
        );

        final container = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(
              AccountStore(
                LinuxKeyringStore(keyring: keyring, files: files),
              ),
            ),
          ],
        );
        addTearDown(container.dispose);

        await container.read(currentAccountProvider.notifier).restore();

        expect(container.read(currentAccountProvider), isNull);
        expect(await container.read(accountsProvider.future), isEmpty);
        expect(container.read(signInBlockedProvider), isTrue);
        expect(
          container.read(keyringFallbackNoticeProvider),
          contains(KeyringFallbackNotice.signInBlocked),
        );
        expect(keyring.data['accounts'], contains('a-token'));
      },
    );

    test('a corrupt current-ID marker returns startup to sign-in', () async {
      final keyring = _FakeKeyring();
      final account = _userAccount('a', 'a-token');
      final seed = _launch(keyring, dir);
      await seed.save([account]);
      await seed.writeCurrentId(account.id);
      await FileKeyValueStore(dir).write(
        _markerKey('currentAccountId'),
        'corrupt',
      );
      keyring.reachable = false;
      final savedKeyringAccounts = keyring.data['accounts'];

      late ProviderContainer container;
      final store = AccountStore(
        LinuxKeyringStore(
          keyring: keyring,
          files: FileKeyValueStore(dir),
          onFallback: (notice) => container
              .read(keyringFallbackNoticeProvider.notifier)
              .report(notice),
        ),
      );
      container = ProviderContainer(
        overrides: [accountStoreProvider.overrideWithValue(store)],
      );
      addTearDown(container.dispose);

      await container.read(currentAccountProvider.notifier).restore();

      expect(container.read(currentAccountProvider), isNull);
      expect(
        container.read(keyringFallbackNoticeProvider),
        contains(KeyringFallbackNotice.signInBlocked),
      );
      final signedIn = _userAccount('b', 'new-token');
      await expectLater(
        container.read(accountsProvider.notifier).upsert(signedIn),
        throwsA(isA<CorruptProfileStateException>()),
      );
      await expectLater(
        container.read(currentAccountProvider.notifier).select(signedIn),
        throwsA(isA<CorruptProfileStateException>()),
      );
      expect(keyring.data['accounts'], savedKeyringAccounts);
      expect(await FileKeyValueStore(dir).read('accounts'), isNull);
      expect(container.read(currentAccountProvider), isNull);
    });

    test(
      'a 401 during failed removal keeps the account retryable after restart',
      () async {
        final account = _userAccount('c', 'c-token');
        final innerFiles = FileKeyValueStore(dir);
        await innerFiles.write(_flagFile, 'true');
        await innerFiles.write('accounts', jsonEncode([account.toJson()]));
        await innerFiles.write(_markerKey('accounts'), 'merge');
        final files = _GatedRemovalIntentFiles(innerFiles);
        final keyring = _FakeKeyring(reachable: false);
        final lifecycle = AccountCacheLifecycle();
        final store = AccountStore(
          LinuxKeyringStore(keyring: keyring, files: files),
        );
        final container = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(store),
            cacheLifecycleProvider.overrideWithValue(lifecycle),
            envelopeCacheProvider.overrideWithValue(_FailOnceEnvelopeCache()),
            imageCacheProvider.overrideWithValue(_NoopImageCache()),
          ],
        );
        addTearDown(container.dispose);
        addTearDown(() {
          if (!files.releaseRemovalIntentWrite.isCompleted) {
            files.releaseRemovalIntentWrite.complete();
          }
        });

        expect(_tokens(await container.read(accountsProvider.future)), [
          'c-token',
        ]);
        await container.read(currentAccountProvider.notifier).select(account);
        final removal = container
            .read(accountsProvider.notifier)
            .remove(account.id);
        await files.removalIntentWriteStarted.future;
        final expiry = container
            .read(currentAccountProvider.notifier)
            .expireIfCurrent(account);
        await pumpEventQueue();

        files.releaseRemovalIntentWrite.complete();
        await expectLater(removal, throwsA(isA<CachePurgeException>()));
        await expiry;

        expect(_tokens(await store.load()), ['c-token']);
        expect(await store.loadRemovalFailures(), contains(account.id));
        expect(lifecycle.isUsable(account.id), isFalse);

        final restartedLifecycle = AccountCacheLifecycle();
        final restartedStore = AccountStore(
          LinuxKeyringStore(keyring: keyring, files: files),
        );
        final restarted = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(restartedStore),
            cacheLifecycleProvider.overrideWithValue(restartedLifecycle),
            envelopeCacheProvider.overrideWithValue(_NoopEnvelopeCache()),
            imageCacheProvider.overrideWithValue(_NoopImageCache()),
          ],
        );
        addTearDown(restarted.dispose);

        expect(_tokens(await restarted.read(accountsProvider.future)), [
          'c-token',
        ]);
        expect(restartedLifecycle.isUsable(account.id), isFalse);
        await restarted.read(accountsProvider.notifier).remove(account.id);
        expect(await restartedStore.load(), isEmpty);
        expect(await restartedStore.loadRemovalFailures(), isEmpty);
      },
    );

    test('uses the file store when no Secret Service is reachable', () async {
      final keyring = _FakeKeyring(reachable: false);
      final store = _launch(keyring, dir);

      await store.save([_account('file-token')]);

      expect(keyring.data, isEmpty);
      expect(_fileExists(dir, 'accounts'), isTrue);
      expect(_tokens(await store.load()), ['file-token']);
    });

    test(
      'fallback permission changes are asynchronous and restrict the directory once',
      () async {
        final directoryRestrictionStarted = Completer<void>();
        final releaseDirectoryRestriction = Completer<ProcessResult>();
        final commands = <List<String>>[];
        final files = FileKeyValueStore(
          dir,
          runProcess: (executable, arguments) {
            expect(executable, 'chmod');
            commands.add(arguments);
            if (arguments.first == '700') {
              if (!directoryRestrictionStarted.isCompleted) {
                directoryRestrictionStarted.complete();
              }
              return releaseDirectoryRestriction.future;
            }
            return Future.value(ProcessResult(0, 0, '', ''));
          },
        );
        final store = AccountStore(
          LinuxKeyringStore(
            keyring: _FakeKeyring(reachable: false),
            files: files,
          ),
        );

        var saveCompleted = false;
        final saving = store
            .save([_userAccount('a', 'a-token')])
            .then((_) => saveCompleted = true);
        await directoryRestrictionStarted.future.timeout(
          const Duration(seconds: 1),
        );

        var eventLoopRan = false;
        Timer.run(() => eventLoopRan = true);
        await Future<void>.delayed(Duration.zero);
        expect(eventLoopRan, isTrue);
        expect(saveCompleted, isFalse);

        releaseDirectoryRestriction.complete(ProcessResult(0, 0, '', ''));
        await saving;
        await store.writeCurrentId('https://keyring.example#a');

        expect(commands.where((args) => args.first == '700'), hasLength(1));
        expect(commands.where((args) => args.first == '600'), hasLength(8));
      },
      skip: Platform.isWindows,
    );

    test('a failed chmod is logged and stays non-fatal', () async {
      final logged = _captureDebugPrint();
      final files = FileKeyValueStore(
        dir,
        runProcess: (executable, arguments) async =>
            ProcessResult(0, 1, '', 'permission denied'),
      );
      final store = AccountStore(
        LinuxKeyringStore(
          keyring: _FakeKeyring(reachable: false),
          files: files,
        ),
      );

      await store.save([_userAccount('a', 'a-token')]);

      expect(_fileExists(dir, 'accounts'), isTrue);
      expect(
        logged.join('\n'),
        contains('FileKeyValueStore chmod failed: ProcessException(1)'),
      );
    }, skip: Platform.isWindows);

    test('moves file values into the keyring on the first launch', () async {
      final files = FileKeyValueStore(dir);
      await AccountStore(files).save([_account('file-token')]);
      await files.write('currentAccountId', 'https://keyring.example#u1');
      await files.write(
        'accountRemovalFailures',
        '["https://gone.example#u2"]',
      );
      final keyring = _FakeKeyring();

      final store = _launch(keyring, dir);

      expect(_tokens(await store.load()), ['file-token']);
      expect(await store.readCurrentId(), 'https://keyring.example#u1');
      expect(await store.loadRemovalFailures(), {'https://gone.example#u2'});
      expect(
        keyring.data.keys,
        containsAll(['accounts', 'currentAccountId', 'accountRemovalFailures']),
      );
      for (final key in [
        'accounts',
        'currentAccountId',
        'accountRemovalFailures',
      ]) {
        expect(_fileExists(dir, key), isFalse, reason: key);
      }
    });

    test(
      'keeps the file and the signed-in account when the read-back differs',
      () async {
        final files = FileKeyValueStore(dir);
        await AccountStore(files).save([_account('file-token')]);

        final corrupt = _FakeKeyring(corruptWrites: true);
        final firstLaunch = _launch(corrupt, dir);

        expect(_tokens(await firstLaunch.load()), ['file-token']);
        expect(_fileExists(dir, 'accounts'), isTrue);
        expect(_fileExists(dir, _markerKey('accounts')), isTrue);

        final repaired = _FakeKeyring()..data.addAll(corrupt.data);
        final nextLaunch = _launch(repaired, dir);

        expect(_tokens(await nextLaunch.load()), ['file-token']);
        expect(_fileExists(dir, 'accounts'), isFalse);
        expect(repaired.data['accounts'], contains('file-token'));
      },
    );

    test(
      'keeps the file and the account when a keyring write fails during the move',
      () async {
        await AccountStore(
          FileKeyValueStore(dir),
        ).save([_account('file-token')]);
        final keyring = _FakeKeyring()..writesToFail = 1;

        final store = _launch(keyring, dir);

        expect(_tokens(await store.load()), ['file-token']);
        expect(_fileExists(dir, 'accounts'), isTrue);
      },
    );

    test(
      'a keyring value is used and never overwritten by a file value',
      () async {
        await AccountStore(
          FileKeyValueStore(dir),
        ).save([_account('file-token')]);
        final keyring = _FakeKeyring()
          ..data['accounts'] = jsonEncode([_account('keyring-token').toJson()]);

        final store = _launch(keyring, dir);

        expect(_tokens(await store.load()), ['keyring-token']);
        expect(_fileExists(dir, 'accounts'), isFalse);
        expect(keyring.data['accounts'], contains('keyring-token'));
        expect(keyring.data['accounts'], isNot(contains('file-token')));
      },
    );

    test(
      'falls back to the file store when a keyring call fails mid-launch',
      () async {
        final keyring = _FakeKeyring();
        final store = _launch(keyring, dir);
        await store.save([_account('first-token')]);

        keyring.reachable = false;
        await store.save([_account('second-token')]);

        expect(_tokens(await store.load()), ['second-token']);
        expect(_fileExists(dir, 'accounts'), isTrue);
      },
    );

    test(
      'with no home directory a reachable keyring cannot take the flag, so saving is refused',
      () async {
        final keyring = _FakeKeyring();
        final store = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: const NoHomeKeyValueStore(),
          ),
        );

        await expectLater(
          store.save([_account('no-home-token')]),
          throwsA(isA<AccountStorageUnavailableException>()),
        );
        expect(keyring.data, isEmpty);
      },
    );

    test('with no home directory and no keyring it refuses to save', () async {
      final keyring = _FakeKeyring(reachable: false);
      final store = AccountStore(
        LinuxKeyringStore(keyring: keyring, files: const NoHomeKeyValueStore()),
      );

      await expectLater(
        store.save([_account('no-home-token')]),
        throwsA(isA<AccountStorageUnavailableException>()),
      );
      expect(keyring.data, isEmpty);
    });

    test(
      'a fallback write during an outage wins over the older keyring copy',
      () async {
        final keyring = _FakeKeyring();
        await _launch(keyring, dir).save([_account('keyring-token')]);
        await _launch(
          keyring,
          dir,
        ).writeCurrentId('https://keyring.example#u1');

        final launch = _launch(keyring, dir);
        expect(_tokens(await launch.load()), ['keyring-token']);
        keyring.reachable = false;
        await launch.save([_account('fallback-token')]);
        expect(_tokens(await launch.load()), ['fallback-token']);

        keyring.reachable = true;
        final next = _launch(keyring, dir);
        expect(_tokens(await next.load()), ['fallback-token']);
        expect(keyring.data['accounts'], contains('fallback-token'));
        expect(keyring.data['accounts'], isNot(contains('keyring-token')));
        expect(keyring.data['currentAccountId'], 'https://keyring.example#u1');
        expect(_fileExists(dir, 'accounts'), isFalse);
        expect(_fileExists(dir, _markerKey('accounts')), isFalse);
      },
    );

    test(
      'an account removed during an outage stays removed on the next launch',
      () async {
        final keyring = _FakeKeyring();
        await _launch(
          keyring,
          dir,
        ).save([_userAccount('a', 'a-token'), _userAccount('b', 'b-token')]);

        final launch = _launch(keyring, dir);
        expect(_tokens(await launch.load()), ['a-token', 'b-token']);
        keyring.reachable = false;
        await launch.save([_userAccount('a', 'a-token')]);
        expect(_tokens(await launch.load()), ['a-token']);

        keyring.reachable = true;
        final next = _launch(keyring, dir);
        expect(_tokens(await next.load()), ['a-token']);
        expect(keyring.data['accounts'], isNot(contains('b-token')));
        expect(_fileExists(dir, 'accounts'), isFalse);
        expect(_fileExists(dir, _markerKey('accounts')), isFalse);
      },
    );

    test(
      'a complete file removal state restores the remaining account during an outage',
      () async {
        final accountA = _userAccount('a', 'a-token');
        final accountB = _userAccount('b', 'b-token');
        final keyring = _FakeKeyring();
        final seed = _launch(keyring, dir);
        await seed.save([accountA, accountB]);
        await seed.writeCurrentId(accountB.id);

        final active = _launch(keyring, dir);
        expect(_tokens(await active.load()), ['a-token', 'b-token']);
        expect(await active.readCurrentId(), accountB.id);
        expect(await active.loadRemovalFailures(), isEmpty);

        keyring.reachable = false;
        await active.save([accountA]);
        await active.writeCurrentId(accountA.id);
        await active.clearRemovalFailed(accountB.id);

        final files = FileKeyValueStore(dir);
        for (final key in [
          'accounts',
          'currentAccountId',
          'accountRemovalFailures',
        ]) {
          expect(await files.read(_markerKey(key)), 'replace');
        }

        final outageRestart = _launch(keyring, dir);
        expect(_tokens(await outageRestart.load()), ['a-token']);
        expect(await outageRestart.readCurrentId(), accountA.id);

        keyring.reachable = true;
        final recovered = _launch(keyring, dir);
        expect(_tokens(await recovered.load()), ['a-token']);
        expect(await recovered.readCurrentId(), accountA.id);
        expect(keyring.data['accounts'], jsonEncode([accountA.toJson()]));
        for (final key in [
          'accounts',
          'currentAccountId',
          'accountRemovalFailures',
        ]) {
          expect(await files.read(_markerKey(key)), isNull);
        }
      },
    );

    test(
      'switching accounts during removal does not recover the accounts journal',
      () async {
        final keyring = _FakeKeyring();
        final accountA = _userAccount('a', 'a-token');
        final accountB = _userAccount('b', 'b-token');
        final seed = _launch(keyring, dir);
        await seed.save([accountA]);
        final innerFiles = FileKeyValueStore(dir);
        await innerFiles.write(
          'accounts',
          jsonEncode([accountA.toJson(), accountB.toJson()]),
        );
        await innerFiles.write(_markerKey('accounts'), 'merge');
        await innerFiles.write('accountRemovalFailures', '[]');
        await innerFiles.write(
          _markerKey('accountRemovalFailures'),
          'replace',
        );
        await innerFiles.write('currentAccountId', accountB.id);
        await innerFiles.write(_markerKey('currentAccountId'), 'replace');
        await innerFiles.write(
          'rollback.currentAccountId',
          jsonEncode({'file': null, 'marker': null, 'state': 'committed'}),
        );

        final gatedFiles = _GatedAccountsMarkerFiles(innerFiles);
        final files = _FailFirstFileDelete(
          gatedFiles,
          'rollback.currentAccountId',
        );
        final lifecycle = AccountCacheLifecycle();
        final store = AccountStore(
          LinuxKeyringStore(keyring: keyring, files: files),
        );
        final container = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(store),
            cacheLifecycleProvider.overrideWithValue(lifecycle),
            envelopeCacheProvider.overrideWithValue(_NoopEnvelopeCache()),
            imageCacheProvider.overrideWithValue(_NoopImageCache()),
          ],
        );
        addTearDown(container.dispose);

        await container.read(currentAccountProvider.notifier).restore();
        expect(container.read(currentAccountProvider)?.id, accountB.id);

        keyring.reachable = false;
        expect(
          await innerFiles.read('rollback.currentAccountId'),
          contains('committed'),
        );
        final removal = container
            .read(accountsProvider.notifier)
            .remove(accountB.id);
        await gatedFiles.markerWriteStarted.future;
        await container.read(currentAccountProvider.notifier).select(accountA);
        gatedFiles.releaseMarkerWrite.complete();
        await removal;

        expect(container.read(currentAccountProvider)?.id, accountA.id);
        keyring.reachable = true;
        final recovered = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(_launch(keyring, dir)),
          ],
        );
        addTearDown(recovered.dispose);

        await recovered.read(currentAccountProvider.notifier).restore();
        expect(
          (await recovered.read(accountsProvider.future)).map((a) => a.id),
          [accountA.id],
        );
        expect(recovered.read(currentAccountProvider)?.id, accountA.id);
      },
    );

    test(
      'a removal written during an outage stays removed on the next launch',
      () async {
        final keyring = _FakeKeyring();
        await _launch(
          keyring,
          dir,
        ).writeCurrentId('https://keyring.example#u1');

        final launch = _launch(keyring, dir);
        expect(await launch.readCurrentId(), 'https://keyring.example#u1');
        keyring.reachable = false;
        await launch.writeCurrentId(null);
        expect(await launch.readCurrentId(), isNull);

        keyring.reachable = true;
        final next = _launch(keyring, dir);
        expect(await next.readCurrentId(), isNull);
        expect(keyring.data.containsKey('currentAccountId'), isFalse);
        expect(_fileExists(dir, 'currentAccountId'), isFalse);
        expect(_fileExists(dir, _markerKey('currentAccountId')), isFalse);
      },
    );

    test(
      'a fallback write fails when its marker cannot be written and reads keep the old value',
      () async {
        await AccountStore(
          FileKeyValueStore(dir),
        ).save([_account('old-token')]);
        final keyring = _FakeKeyring(reachable: false);
        final store = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: _FaultyFiles(
              FileKeyValueStore(dir),
              failWrite: {_markerKey('accounts')},
            ),
          ),
        );

        await expectLater(
          store.save([_account('file-token')]),
          throwsException,
        );
        expect(_tokens(await store.load()), ['old-token']);
        expect(_fileExists(dir, _markerKey('accounts')), isFalse);
      },
    );

    test(
      'a removal fails when its marker cannot be written and reads keep the old value',
      () async {
        await FileKeyValueStore(
          dir,
        ).write('currentAccountId', 'https://keyring.example#u1');
        final keyring = _FakeKeyring(reachable: false);
        final store = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: _FaultyFiles(
              FileKeyValueStore(dir),
              failWrite: {_markerKey('currentAccountId')},
            ),
          ),
        );

        await expectLater(store.writeCurrentId(null), throwsException);
        expect(await store.readCurrentId(), 'https://keyring.example#u1');
        expect(_fileExists(dir, _markerKey('currentAccountId')), isFalse);
      },
    );

    test(
      'a retry after rollback cleanup failure keeps an account removal as replace',
      () async {
        final accounts = [
          _userAccount('a', 'a-token'),
          _userAccount('b', 'b-token'),
        ];
        final keyring = _FakeKeyring();
        await _launch(keyring, dir).save(accounts);
        final files = _FailFirstFileDelete(
          _FailFirstFileWrite(FileKeyValueStore(dir), _markerKey('accounts')),
          'rollback.accounts',
        );
        final store = AccountStore(
          LinuxKeyringStore(keyring: keyring, files: files),
        );
        expect(_tokens(await store.load()), ['a-token', 'b-token']);

        keyring.reachable = false;
        await expectLater(store.save([accounts.first]), throwsException);
        expect(
          await FileKeyValueStore(dir).read('rollback.accounts'),
          isNotNull,
        );

        await store.save([accounts.first]);
        expect(
          await FileKeyValueStore(dir).read(_markerKey('accounts')),
          'replace',
        );

        keyring.reachable = true;
        expect(_tokens(await _launch(keyring, dir).load()), ['a-token']);
      },
    );

    test(
      'a failed fallback delete retry preserves the recovered file value',
      () async {
        const accountId = 'https://keyring.example#u1';
        final innerFiles = FileKeyValueStore(dir);
        await innerFiles.write(_flagFile, 'true');
        await innerFiles.write('currentAccountId', accountId);
        await innerFiles.write(_markerKey('currentAccountId'), 'replace');
        final keyring = _FakeKeyring(reachable: false);
        final files = _FailDeleteMarkerAndFirstRestoreFiles(
          innerFiles,
          _markerKey('currentAccountId'),
        );
        final store = AccountStore(
          LinuxKeyringStore(keyring: keyring, files: files),
        );

        await expectLater(store.writeCurrentId(null), throwsException);
        expect(await innerFiles.read('rollback.currentAccountId'), isNotNull);

        await expectLater(store.writeCurrentId(null), throwsException);
        expect(await innerFiles.read('currentAccountId'), accountId);
        expect(
          await innerFiles.read(_markerKey('currentAccountId')),
          'replace',
        );
        expect(await innerFiles.read('rollback.currentAccountId'), isNull);
        expect(await _launch(keyring, dir).readCurrentId(), accountId);
      },
    );

    test(
      'a reconciliation step that fails keeps the marker, the file and the signed-in account',
      () async {
        final keyring = _FakeKeyring(reachable: false);
        await _launch(keyring, dir).save([_account('file-token')]);
        expect(_fileExists(dir, _markerKey('accounts')), isTrue);

        keyring.reachable = true;
        keyring.writesToFail = 1;
        final failed = _launch(keyring, dir);
        expect(_tokens(await failed.load()), ['file-token']);
        expect(_fileExists(dir, 'accounts'), isTrue);
        expect(_fileExists(dir, _markerKey('accounts')), isTrue);
        expect(keyring.data.containsKey('accounts'), isFalse);

        final next = _launch(keyring, dir);
        expect(_tokens(await next.load()), ['file-token']);
        expect(_fileExists(dir, 'accounts'), isFalse);
        expect(_fileExists(dir, _markerKey('accounts')), isFalse);
      },
    );

    test(
      'a keyring write whose file cleanup fails still saves, and the next launch removes the file',
      () async {
        final keyring = _FakeKeyring();
        await _launch(keyring, dir).save([_userAccount('a', 'a-token')]);
        await FileKeyValueStore(dir).write(
          'accounts',
          jsonEncode([_userAccount('old', 'old-token').toJson()]),
        );

        final failing = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: _FaultyFiles(
              FileKeyValueStore(dir),
              failDelete: {'accounts'},
            ),
          ),
        );
        await failing.save([_userAccount('b', 'b-token')]);
        expect(keyring.data['accounts'], contains('b-token'));
        expect(_tokens(await failing.load()), ['b-token']);

        final next = _launch(keyring, dir);
        expect(_tokens(await next.load()), ['b-token']);
        expect(_fileExists(dir, 'accounts'), isFalse);
      },
    );

    test('a failed keyring read-back logs why restore was unverified', () async {
      final logged = _captureDebugPrint();
      final notices = <KeyringFallbackNotice>[];
      await AccountStore(FileKeyValueStore(dir)).save([_account('file-token')]);

      expect(
        _tokens(
          await _launch(
            _FakeKeyring(corruptWrites: true),
            dir,
            onFallback: notices.add,
          ).load(),
        ),
        ['file-token'],
      );
      expect(notices, contains(KeyringFallbackNotice.usingFileStorage));

      expect(
        logged.join('\n'),
        contains(
          'LinuxKeyringStore restore did not verify for accounts: read-back-mismatch',
        ),
      );
    });

    test(
      'a stale file left by a failed cleanup does not overwrite the keyring after an outage',
      () async {
        final keyring = _FakeKeyring();
        await _launch(keyring, dir).save([_userAccount('a', 'a-token')]);
        await FileKeyValueStore(dir).write(
          'accounts',
          jsonEncode([_userAccount('old', 'old-token').toJson()]),
        );

        final failing = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: _FaultyFiles(
              FileKeyValueStore(dir),
              failDelete: {'accounts'},
            ),
          ),
        );
        await failing.save([_userAccount('b', 'b-token')]);
        expect(_fileExists(dir, 'accounts'), isTrue);

        keyring.reachable = false;
        await _launch(keyring, dir).load();
        expect(_fileExists(dir, _markerKey('accounts')), isFalse);

        keyring.reachable = true;
        final next = _launch(keyring, dir);
        expect(_tokens(await next.load()), ['b-token']);
        expect(keyring.data['accounts'], contains('b-token'));
        expect(_fileExists(dir, 'accounts'), isFalse);
      },
    );

    test(
      'a stale file copy that cannot be removed does not win when the keyring drops mid-launch',
      () async {
        final keyring = _FakeKeyring();
        await _launch(keyring, dir).save([_userAccount('a', 'keyring-token')]);
        await FileKeyValueStore(dir).write(
          'accounts',
          jsonEncode([_userAccount('old', 'stale-token').toJson()]),
        );

        final launch = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: _FaultyFiles(
              FileKeyValueStore(dir),
              failDelete: {'accounts'},
            ),
          ),
        );
        expect(_tokens(await launch.load()), ['keyring-token']);

        keyring.reachable = false;
        expect(_tokens(await launch.load()), ['keyring-token']);
      },
    );

    test(
      'a removal whose file copy cannot be removed fails and leaves the keyring copy',
      () async {
        final keyring = _FakeKeyring();
        await _launch(
          keyring,
          dir,
        ).writeCurrentId('https://keyring.example#u1');

        final store = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: _FaultyFiles(
              FileKeyValueStore(dir),
              failDelete: {'currentAccountId'},
            ),
          ),
        );
        await expectLater(store.writeCurrentId(null), throwsException);
        expect(keyring.data['currentAccountId'], 'https://keyring.example#u1');
      },
    );

    test(
      'a no-op keyring delete falls back to a marker that keeps the value deleted after restart',
      () async {
        final keyring = _FakeKeyring();
        await _launch(
          keyring,
          dir,
        ).writeCurrentId('https://keyring.example#u1');
        keyring.noOpDeletes.add('currentAccountId');

        final first = _launch(keyring, dir);
        await first.writeCurrentId(null);
        expect(await first.readCurrentId(), isNull);
        expect(keyring.data['currentAccountId'], 'https://keyring.example#u1');
        expect(_fileExists(dir, _markerKey('currentAccountId')), isTrue);

        keyring.noOpDeletes.clear();
        expect(await _launch(keyring, dir).readCurrentId(), isNull);
        expect(keyring.data.containsKey('currentAccountId'), isFalse);
        expect(_fileExists(dir, _markerKey('currentAccountId')), isFalse);
      },
    );

    test(
      'failed sign-out marker publication does not restore an unmarked stale current ID',
      () async {
        final keyring = _FakeKeyring();
        await _launch(
          keyring,
          dir,
        ).writeCurrentId('https://keyring.example#current');
        await FileKeyValueStore(
          dir,
        ).write('currentAccountId', 'https://stale.example#stale');
        keyring.deleteThenFailKeys.add('currentAccountId');
        final files = _StaleCurrentIdRollbackFiles(FileKeyValueStore(dir));
        final store = AccountStore(
          LinuxKeyringStore(keyring: keyring, files: files),
        );

        expect(await store.readCurrentId(), 'https://keyring.example#current');
        await expectLater(store.writeCurrentId(null), throwsException);

        expect(keyring.data.containsKey('currentAccountId'), isFalse);
        expect(await FileKeyValueStore(dir).read('currentAccountId'), isNull);
        expect(_fileExists(dir, _markerKey('currentAccountId')), isFalse);
        expect(await _launch(keyring, dir).readCurrentId(), isNull);
      },
    );

    test(
      'a cold-outage sign-in keeps the keyring accounts, and the new account is current',
      () async {
        final keyring = _FakeKeyring();
        final first = _launch(keyring, dir);
        await first.save([
          _userAccount('a', 'a-token'),
          _userAccount('b', 'b-token'),
        ]);
        await first.writeCurrentId('https://keyring.example#a');

        keyring.reachable = false;
        final cold = _launch(keyring, dir);
        expect(await cold.load(), isEmpty);
        await cold.save([_userAccount('c', 'c-token')]);
        await cold.writeCurrentId('https://keyring.example#c');

        keyring.reachable = true;
        final next = _launch(keyring, dir);
        expect(_tokens(await next.load()), ['a-token', 'b-token', 'c-token']);
        expect(await next.readCurrentId(), 'https://keyring.example#c');
        expect(keyring.data['accounts'], contains('c-token'));
        expect(_fileExists(dir, 'accounts'), isFalse);
        expect(_fileExists(dir, _markerKey('accounts')), isFalse);
      },
    );

    test(
      'a successful empty accounts probe selects replacement after later reads fail',
      () async {
        final keyring = _FakeKeyring()..readsLeft = 1;
        final files = FileKeyValueStore(dir);
        await files.write(_flagFile, 'true');
        final store = _launch(keyring, dir);

        await store.save([_userAccount('c', 'c-token')]);

        expect(await files.read(_markerKey('accounts')), 'replace');
        expect(store.shouldPruneExpiredAccounts, isFalse);
      },
    );

    test(
      'a failed second accounts-file read preserves the probed list when signing in',
      () async {
        final accountA = _userAccount('a', 'a-token');
        final accountC = _userAccount('c', 'c-token');
        final keyring = _FakeKeyring()
          ..data['accounts'] = jsonEncode([accountA.toJson()]);
        final innerFiles = FileKeyValueStore(dir);
        await innerFiles.write(_flagFile, 'true');
        final files = _FailNthFileRead(innerFiles, 'accounts', 2);
        final store = AccountStore(
          LinuxKeyringStore(keyring: keyring, files: files),
        );

        final accounts = await store.load();
        await store.save([...accounts, accountC]);

        final restarted = _launch(keyring, dir);
        expect(_tokens(await restarted.load()), ['a-token', 'c-token']);
        expect(
          keyring.data['accounts'],
          jsonEncode([accountA.toJson(), accountC.toJson()]),
        );
      },
    );

    test(
      'a failed keyring-held flag write keeps probed accounts during sign-in',
      () async {
        final accountA = _userAccount('a', 'a-token');
        final stale = _userAccount('stale', 'stale-token');
        final accountC = _userAccount('c', 'c-token');
        final keyring = _FakeKeyring()
          ..data['accounts'] = jsonEncode([accountA.toJson()]);
        final innerFiles = FileKeyValueStore(dir);
        await innerFiles.write(_flagFile, 'true');
        await innerFiles.write('accounts', jsonEncode([stale.toJson()]));
        final files = _FaultyFiles(
          innerFiles,
          failRead: {_flagFile},
          failWrite: {_flagFile},
        );
        final store = AccountStore(
          LinuxKeyringStore(keyring: keyring, files: files),
        );

        final accounts = await store.load();
        expect(_tokens(accounts), ['a-token']);
        await store.save([...accounts, accountC]);

        expect(_tokens(await _launch(keyring, dir).load()), [
          'a-token',
          'c-token',
        ]);
      },
    );

    test(
      'a failed keyring-held flag write keeps pending removals closed',
      () async {
        final accountA = _userAccount('a', 'a-token');
        final keyring = _FakeKeyring()
          ..data['accounts'] = jsonEncode([accountA.toJson()])
          ..data['currentAccountId'] = accountA.id
          ..data['accountRemovalFailures'] = jsonEncode([accountA.id]);
        final innerFiles = FileKeyValueStore(dir);
        await innerFiles.write('accountRemovalFailures', '[]');
        final files = _FaultyFiles(innerFiles, failWrite: {_flagFile});
        final lifecycle = AccountCacheLifecycle();
        final container = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(
              AccountStore(LinuxKeyringStore(keyring: keyring, files: files)),
            ),
            cacheLifecycleProvider.overrideWithValue(lifecycle),
          ],
        );
        addTearDown(container.dispose);

        await container.read(currentAccountProvider.notifier).restore();

        expect(container.read(currentAccountProvider)?.id, accountA.id);
        expect(
          (await container.read(accountsProvider.future)).map((a) => a.id),
          [accountA.id],
        );
        expect(lifecycle.isUsable(accountA.id), isFalse);
        expect(await innerFiles.read(_flagFile), isNull);
      },
    );

    test(
      'a flag write failure is reported when cached removal data is corrupt',
      () async {
        final keyring = _FakeKeyring()
          ..data['accountRemovalFailures'] = '{malformed';
        final innerFiles = FileKeyValueStore(dir);
        await innerFiles.write('accountRemovalFailures', '[]');
        final files = _FaultyFiles(innerFiles, failWrite: {_flagFile});
        final notices = <KeyringFallbackNotice>[];
        final store = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: files,
            onFallback: notices.add,
          ),
        );

        await store.load();
        await expectLater(
          store.loadRemovalFailures(),
          throwsA(isA<CorruptProfileStateException>()),
        );

        expect(
          notices,
          contains(KeyringFallbackNotice.profileStorageUnavailable),
        );
        expect(notices, contains(KeyringFallbackNotice.corruptProfileData));
      },
    );

    test(
      'a reconcile read failure is reported when cached removal data is corrupt',
      () async {
        final keyring = _FakeKeyring()
          ..data['accountRemovalFailures'] = '{malformed';
        final innerFiles = FileKeyValueStore(dir);
        await innerFiles.write('accountRemovalFailures', '[]');
        final files = _FailReconcileReadAfterKeyringProbe(
          innerFiles,
          keyring,
          'accountRemovalFailures',
        );
        final notices = <KeyringFallbackNotice>[];
        final store = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: files,
            onFallback: notices.add,
          ),
        );

        await store.load();
        await expectLater(
          store.loadRemovalFailures(),
          throwsA(isA<CorruptProfileStateException>()),
        );

        expect(
          notices,
          contains(KeyringFallbackNotice.profileStorageUnavailable),
        );
        expect(notices, contains(KeyringFallbackNotice.corruptProfileData));
      },
    );

    test(
      'a cached keyring list still blocks accounts with unreadable removals',
      () async {
        final accountA = _userAccount('a', 'a-token');
        final keyring = _FakeKeyring()
          ..data['accounts'] = jsonEncode([accountA.toJson()])
          ..data['currentAccountId'] = accountA.id
          ..data['accountRemovalFailures'] = jsonEncode([accountA.id])
          ..unreadableKeys.add('accountRemovalFailures');
        final innerFiles = FileKeyValueStore(dir);
        await innerFiles.write(_flagFile, 'true');
        final files = _FailNthFileRead(innerFiles, 'accounts', 2);
        final container = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(
              AccountStore(LinuxKeyringStore(keyring: keyring, files: files)),
            ),
            cacheLifecycleProvider.overrideWithValue(AccountCacheLifecycle()),
          ],
        );
        addTearDown(container.dispose);

        await container.read(currentAccountProvider.notifier).restore();

        expect(container.read(currentAccountProvider), isNull);
        expect(await container.read(accountsProvider.future), isEmpty);
        expect(container.read(signInBlockedProvider), isTrue);
      },
    );

    test(
      'a replacement retry verifies keyring removals after a failed probe read',
      () async {
        final accountA = _userAccount('a', 'a-token');
        final keyring = _FakeKeyring()
          ..data['accounts'] = jsonEncode([accountA.toJson()])
          ..data['accountRemovalFailures'] = jsonEncode([accountA.id])
          ..data['currentAccountId'] = accountA.id;
        final innerFiles = FileKeyValueStore(dir);
        await innerFiles.write(_flagFile, 'true');
        await innerFiles.write('accounts', jsonEncode([accountA.toJson()]));
        await innerFiles.write(_markerKey('accounts'), 'replace');
        await innerFiles.write('currentAccountId', accountA.id);
        await innerFiles.write(_markerKey('currentAccountId'), 'replace');
        final files = _FailNthFileRead(innerFiles, 'accounts', 1);
        final lifecycle = AccountCacheLifecycle();
        final container = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(
              AccountStore(LinuxKeyringStore(keyring: keyring, files: files)),
            ),
            cacheLifecycleProvider.overrideWithValue(lifecycle),
          ],
        );
        addTearDown(container.dispose);

        await container.read(currentAccountProvider.notifier).restore();

        expect(container.read(currentAccountProvider)?.id, accountA.id);
        expect(
          (await container.read(accountsProvider.future)).map((a) => a.id),
          [accountA.id],
        );
        expect(keyring.touched, contains('read accountRemovalFailures'));
        expect(lifecycle.isUsable(accountA.id), isFalse);
      },
    );

    test(
      'a confirmed absent fallback marker preserves the probed keyring list',
      () async {
        final accountA = _userAccount('a', 'a-token');
        final accountC = _userAccount('c', 'c-token');
        final keyring = _FakeKeyring()
          ..data['accounts'] = jsonEncode([accountA.toJson()]);
        final innerFiles = FileKeyValueStore(dir);
        await innerFiles.write(_flagFile, 'true');
        final files = _FailNthFileRead(
          innerFiles,
          _markerKey('accounts'),
          4,
        );
        final store = AccountStore(
          LinuxKeyringStore(keyring: keyring, files: files),
        );

        final accounts = await store.load();
        await store.save([...accounts, accountC]);

        final restarted = _launch(keyring, dir);
        expect(_tokens(await restarted.load()), ['a-token', 'c-token']);
      },
    );

    test(
      'a current-ID marker retry keeps the verified keyring ID',
      () async {
        final accountA = _userAccount('a', 'a-token');
        final keyring = _FakeKeyring()
          ..data['accounts'] = jsonEncode([accountA.toJson()])
          ..data['currentAccountId'] = accountA.id;
        final innerFiles = FileKeyValueStore(dir);
        await innerFiles.write(_flagFile, 'true');
        await innerFiles.write(
          'currentAccountId',
          'https://keyring.example#stale',
        );
        // The first two reads are leftover cleanup and legacy staging; fail
        // the reconciliation read, then let startup confirm the marker absent.
        final files = _FailNthFileRead(
          innerFiles,
          _markerKey('currentAccountId'),
          3,
        );
        final container = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(
              AccountStore(LinuxKeyringStore(keyring: keyring, files: files)),
            ),
          ],
        );
        addTearDown(container.dispose);

        await container.read(currentAccountProvider.notifier).restore();

        expect(container.read(currentAccountProvider)?.id, accountA.id);
      },
    );

    test(
      'a cold-outage save neither serves nor keeps a stale file copy',
      () async {
        final keyring = _FakeKeyring();
        await _launch(keyring, dir).save([_userAccount('b', 'b-token')]);
        await FileKeyValueStore(dir).write(
          'accounts',
          jsonEncode([_userAccount('old', 'old-token').toJson()]),
        );

        keyring.reachable = false;
        final cold = _launch(keyring, dir);
        expect(await cold.load(), isEmpty);
        await cold.save([_userAccount('d', 'd-token')]);
        expect(_tokens(await cold.load()), ['d-token']);

        keyring.reachable = true;
        final next = _launch(keyring, dir);
        expect(_tokens(await next.load()), ['b-token', 'd-token']);
        expect(keyring.data['accounts'], isNot(contains('old-token')));
        expect(_fileExists(dir, 'accounts'), isFalse);
        expect(_fileExists(dir, _markerKey('accounts')), isFalse);
      },
    );

    test(
      'a cold-outage removal of an account added in that outage keeps the keyring accounts',
      () async {
        final keyring = _FakeKeyring();
        await _launch(
          keyring,
          dir,
        ).save([_userAccount('a', 'a-token'), _userAccount('b', 'b-token')]);

        keyring.reachable = false;
        final cold = _launch(keyring, dir);
        await cold.save([_userAccount('c', 'c-token')]);
        await cold.save([]);
        expect(await cold.load(), isEmpty);

        keyring.reachable = true;
        final next = _launch(keyring, dir);
        expect(_tokens(await next.load()), ['a-token', 'b-token']);
        expect(keyring.data['accounts'], isNot(contains('c-token')));
        expect(_fileExists(dir, 'accounts'), isFalse);
        expect(_fileExists(dir, _markerKey('accounts')), isFalse);
      },
    );

    test(
      'a second cold-outage launch reads and extends the first one\'s list',
      () async {
        final keyring = _FakeKeyring();
        await _launch(keyring, dir).save([_userAccount('a', 'a-token')]);

        keyring.reachable = false;
        await _launch(keyring, dir).save([_userAccount('c', 'c-token')]);

        final second = _launch(keyring, dir);
        expect(_tokens(await second.load()), ['c-token']);
        await second.save([
          _userAccount('c', 'c-token'),
          _userAccount('d', 'd-token'),
        ]);

        keyring.reachable = true;
        final next = _launch(keyring, dir);
        expect(_tokens(await next.load()), ['a-token', 'c-token', 'd-token']);
        expect(_fileExists(dir, 'accounts'), isFalse);
      },
    );

    test(
      'a profile without the flag and with no Secret Service reads its accounts back across launches',
      () async {
        final keyring = _FakeKeyring(reachable: false);
        await _launch(keyring, dir).save([_userAccount('a', 'a-token')]);

        final second = _launch(keyring, dir);
        expect(_tokens(await second.load()), ['a-token']);
        await second.save([
          _userAccount('a', 'a-token'),
          _userAccount('b', 'b-token'),
        ]);

        final third = _launch(keyring, dir);
        expect(_tokens(await third.load()), ['a-token', 'b-token']);
        expect(keyring.data, isEmpty);
        expect(_fileNames(dir), isNot(contains(_flagFile)));
      },
    );

    test(
      'a merge reconciliation step that fails keeps the marker, the file and the partial list',
      () async {
        final keyring = _FakeKeyring();
        await _launch(keyring, dir).save([_userAccount('a', 'a-token')]);

        keyring.reachable = false;
        await _launch(keyring, dir).save([_userAccount('c', 'c-token')]);

        keyring.reachable = true;
        keyring.writesToFail = 1;
        final failed = _launch(keyring, dir);
        expect(_tokens(await failed.load()), ['c-token']);
        expect(_fileExists(dir, 'accounts'), isTrue);
        expect(_fileExists(dir, _markerKey('accounts')), isTrue);

        final next = _launch(keyring, dir);
        expect(_tokens(await next.load()), ['a-token', 'c-token']);
        expect(_fileExists(dir, _markerKey('accounts')), isFalse);
      },
    );

    test(
      'an unstaged merge removes an unreadable pre-merge leftover before staging',
      () async {
        final account = _userAccount('c', 'c-token');
        final keyring = _FakeKeyring()..nonStringKeys.add('accounts.premerge');
        final files = FileKeyValueStore(dir);
        await files.write(_flagFile, 'true');
        await files.write('accounts', jsonEncode([account.toJson()]));
        await files.write(_markerKey('accounts'), 'merge');

        final store = _launch(keyring, dir);

        expect(_tokens(await store.load()), ['c-token']);
        expect(keyring.data['accounts'], jsonEncode([account.toJson()]));
        expect(keyring.nonStringKeys, isNot(contains('accounts.premerge')));
        expect(_fileExists(dir, 'accounts'), isFalse);
        expect(await files.read(_markerKey('accounts')), isNull);
      },
    );

    test(
      'a malformed staged account merge reports corrupt profile data',
      () async {
        final keyring = _FakeKeyring();
        await _launch(keyring, dir).save([_userAccount('a', 'a-token')]);
        keyring.data['accounts.premerge'] = 'malformed';
        await FileKeyValueStore(dir).write(
          'accounts',
          jsonEncode([_userAccount('c', 'c-token').toJson()]),
        );
        await FileKeyValueStore(dir).write(_markerKey('accounts'), 'merge');
        await FileKeyValueStore(dir).write('staged.accounts', 'accounts');
        final notices = <KeyringFallbackNotice>[];
        final recovering = _launch(keyring, dir, onFallback: notices.add);

        expect(_tokens(await recovering.load()), ['c-token']);
        expect(notices, contains(KeyringFallbackNotice.corruptProfileData));
        expect(notices, isNot(contains(KeyringFallbackNotice.usingFileStorage)));
        expect(_fileExists(dir, _markerKey('accounts')), isTrue);
      },
    );

    test(
      'a staged account merge recovers from an unreadable main value',
      () async {
        final accountA = _userAccount('a', 'a-token');
        final accountC = _userAccount('c', 'c-token');
        final keyring = _FakeKeyring()
          ..data['accounts'] = 'non-string value'
          ..data['accounts.premerge'] =
              jsonEncode([accountA.toJson()])
          ..unreadableUntilWrittenKeys.add('accounts');
        final files = FileKeyValueStore(dir);
        await files.write('accounts', jsonEncode([accountC.toJson()]));
        await files.write(_markerKey('accounts'), 'merge');
        await files.write('staged.accounts', 'accounts');

        final store = _launch(keyring, dir);
        expect(_tokens(await store.load()), ['a-token', 'c-token']);
        expect(keyring.data['accounts'], isNot('non-string value'));
        expect(
          _tokens(
            (jsonDecode(keyring.data['accounts']!) as List)
                .map((entry) => Account.fromJson(entry as Map<String, dynamic>))
                .toList(),
          ),
          ['a-token', 'c-token'],
        );
        expect(
          keyring.touched.indexOf('write accounts'),
          lessThan(keyring.touched.lastIndexOf('read accounts')),
        );
        expect(await files.read('accounts'), isNull);
        expect(await files.read(_markerKey('accounts')), isNull);
        expect(await files.read('staged.accounts'), isNull);
      },
    );

    test(
      'a stale staged removal record that cannot be cleared keeps a replace-marked account closed',
      () async {
        final keyring = _FakeKeyring();
        final account = _userAccount('a', 'a-token');
        final seed = _launch(keyring, dir);
        await seed.save([account]);
        await seed.markRemovalFailed(account.id);
        await seed.writeCurrentId(account.id);

        final files = FileKeyValueStore(dir);
        await files.write('accounts', jsonEncode([account.toJson()]));
        await files.write(_markerKey('accounts'), 'replace');
        await files.write(
          'staged.accountRemovalFailures',
          'accountRemovalFailures',
        );
        final store = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: _FaultyFiles(
              files,
              failDelete: {'staged.accountRemovalFailures'},
            ),
          ),
        );
        final container = ProviderContainer(
          overrides: [accountStoreProvider.overrideWithValue(store)],
        );
        addTearDown(container.dispose);

        await container.read(currentAccountProvider.notifier).restore();
        expect(await container.read(accountsProvider.future), isEmpty);
        await expectLater(
          container
              .read(accountsProvider.notifier)
              .upsert(account),
          throwsA(isA<CorruptProfileStateException>()),
        );

        expect(container.read(currentAccountProvider), isNull);
        expect(_fileExists(dir, 'staged.accountRemovalFailures'), isTrue);
        expect(await files.read(_markerKey('accounts')), 'replace');
      },
    );

    test(
      'restore leaves a cold-outage merge staged when keyring removal state is unreadable',
      () async {
        final keyring = _FakeKeyring();
        final removed = _userAccount('a', 'a-token');
        final added = _userAccount('c', 'c-token');
        final first = _launch(keyring, dir);
        await first.save([removed]);
        await first.markRemovalFailed(removed.id);
        await first.writeCurrentId(removed.id);
        final originalAccounts = keyring.data['accounts'];

        keyring.reachable = false;
        final outage = _launch(keyring, dir);
        expect(await outage.load(), isEmpty);
        await outage.save([added]);
        await outage.writeCurrentId(added.id);

        keyring.reachable = true;
        keyring.unreadableKeys.add('accountRemovalFailures');
        final lifecycle = AccountCacheLifecycle();
        final failing = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(_launch(keyring, dir)),
            cacheLifecycleProvider.overrideWithValue(lifecycle),
          ],
        );
        addTearDown(failing.dispose);

        await failing.read(currentAccountProvider.notifier).restore();

        expect(failing.read(currentAccountProvider), isNull);
        expect(await failing.read(accountsProvider.future), isEmpty);
        expect(failing.read(signInBlockedProvider), isTrue);
        expect(keyring.data['accounts'], originalAccounts);
        expect(_fileExists(dir, 'accounts'), isTrue);
        expect(_fileExists(dir, _markerKey('accounts')), isTrue);

        keyring.unreadableKeys.clear();
        final recoveredLifecycle = AccountCacheLifecycle();
        final recovered = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(_launch(keyring, dir)),
            cacheLifecycleProvider.overrideWithValue(recoveredLifecycle),
          ],
        );
        addTearDown(recovered.dispose);

        await recovered.read(currentAccountProvider.notifier).restore();

        expect(_tokens(await recovered.read(accountsProvider.future)), [
          'a-token',
          'c-token',
        ]);
        expect(recoveredLifecycle.isUsable(removed.id), isFalse);
        expect(_fileExists(dir, _markerKey('accounts')), isFalse);
      },
    );

    test(
      'a replace restore keeps keyring accounts when removal state is unreadable',
      () async {
        final keyring = _FakeKeyring();
        final probed = _userAccount('a', 'a-token');
        final replacement = _userAccount('c', 'c-token');
        final seed = _launch(keyring, dir);
        await seed.save([probed]);
        await seed.writeCurrentId(probed.id);

        final files = FileKeyValueStore(dir);
        await files.write('accounts', jsonEncode([replacement.toJson()]));
        await files.write(_markerKey('accounts'), 'replace');
        await files.write('currentAccountId', replacement.id);
        await files.write(_markerKey('currentAccountId'), 'replace');
        keyring.unreadableKeys.add('accountRemovalFailures');

        final container = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(_launch(keyring, dir)),
          ],
        );
        addTearDown(container.dispose);

        await container.read(currentAccountProvider.notifier).restore();

        expect(await container.read(accountsProvider.future), isEmpty);
        expect(container.read(currentAccountProvider), isNull);
        expect(
          container.read(keyringFallbackNoticeProvider),
          contains(KeyringFallbackNotice.signInBlocked),
        );
        expect(keyring.data['accounts'], jsonEncode([probed.toJson()]));
        expect(
          await files.read('accounts'),
          jsonEncode([replacement.toJson()]),
        );
        expect(await files.read(_markerKey('accounts')), 'replace');
      },
    );

    test(
      'a failed replace marker probe keeps its pending account closed',
      () async {
        final account = _userAccount('a', 'a-token');
        final keyring = _FakeKeyring();
        final seed = _launch(keyring, dir);
        await seed.save([account]);
        await seed.writeCurrentId(account.id);
        await seed.markRemovalFailed(account.id);

        final files = FileKeyValueStore(dir);
        await files.write('accounts', jsonEncode([account.toJson()]));
        await files.write(_markerKey('accounts'), 'replace');
        await files.write('currentAccountId', account.id);
        await files.write(_markerKey('currentAccountId'), 'replace');
        final store = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: _FailNthFileRead(files, _markerKey('accounts'), 1),
          ),
        );
        final lifecycle = AccountCacheLifecycle();
        final container = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(store),
            cacheLifecycleProvider.overrideWithValue(lifecycle),
          ],
        );
        addTearDown(container.dispose);

        await container.read(currentAccountProvider.notifier).restore();

        expect(container.read(currentAccountProvider)?.id, account.id);
        expect(lifecycle.isUsable(account.id), isFalse);
        expect(
          () => lifecycle.acquire(account.id),
          throwsA(isA<AccountCacheClosedException>()),
        );
        expect(await store.loadRemovalFailures(), {account.id});
        expect(keyring.touched, contains('read accountRemovalFailures'));
      },
    );

    test(
      'cached accounts after migration failure require removal state',
      () async {
        final account = _userAccount('a', 'a-token');
        final keyring = _FakeKeyring();
        final seed = _launch(keyring, dir);
        await seed.save([account]);
        await seed.writeCurrentId(account.id);
        await seed.markRemovalFailed(account.id);

        final files = FileKeyValueStore(dir);
        await files.write('accountRemovalFailures', jsonEncode([]));
        await files.write(_markerKey('accountRemovalFailures'), 'merge');
        keyring.unreadableKeys.add('accountRemovalFailures');
        final recovering = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: _FailNthFileRead(files, 'accounts', 2),
          ),
        );

        expect(_tokens(await recovering.load()), ['a-token']);
        await expectLater(
          recovering.loadRemovalFailures(),
          throwsA(isA<CorruptProfileStateException>()),
        );
      },
    );

    test(
      'a replace restore repairs an unreadable keyring list and keeps removals',
      () async {
        final accountA = _userAccount('a', 'a-token');
        final accountC = _userAccount('c', 'c-token');
        final keyring = _FakeKeyring()
          ..data['accounts'] = 'unreadable keyring value'
          ..data['accountRemovalFailures'] = jsonEncode([accountA.id])
          ..nonStringKeys.add('accounts')
          ..unreadableUntilWrittenKeys.add('accounts');
        final files = FileKeyValueStore(dir);
        final replacement = jsonEncode([accountA.toJson(), accountC.toJson()]);
        await files.write(_flagFile, 'true');
        await files.write('accounts', replacement);
        await files.write(_markerKey('accounts'), 'replace');
        final store = _launch(keyring, dir);

        expect(_tokens(await store.load()), [
          'a-token',
          'c-token',
        ]);
        expect(await store.loadRemovalFailures(), {accountA.id});
        final removalRead =
            keyring.touched.indexOf('read accountRemovalFailures');
        final accountsWrite = keyring.touched.indexOf('write accounts');
        expect(removalRead, greaterThanOrEqualTo(0));
        expect(removalRead, lessThan(accountsWrite));
        expect(
          keyring.data['accountRemovalFailures'],
          jsonEncode([accountA.id]),
        );
        expect(keyring.data['accounts'], replacement);
        expect(keyring.unreadableUntilWrittenKeys, isNot(contains('accounts')));
        expect(_fileExists(dir, 'accounts'), isFalse);
        expect(_fileExists(dir, _markerKey('accounts')), isFalse);
      },
    );

    test(
      'a merged account stays closed when removal state is unreadable',
      () async {
        final account = _userAccount('a', 'a-token');
        final keyring = _FakeKeyring()
          ..data['accounts'] = '[]'
          ..data['accountRemovalFailures'] = jsonEncode([account.id])
          ..unreadableKeys.add('accountRemovalFailures');
        final files = FileKeyValueStore(dir);
        await files.write(_flagFile, 'true');
        await files.write('accounts', jsonEncode([account.toJson()]));
        await files.write(_markerKey('accounts'), 'merge');
        await files.write('currentAccountId', account.id);
        await files.write(_markerKey('currentAccountId'), 'merge');
        final container = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(
              AccountStore(LinuxKeyringStore(keyring: keyring, files: files)),
            ),
          ],
        );
        addTearDown(container.dispose);

        await container.read(currentAccountProvider.notifier).restore();

        expect(container.read(currentAccountProvider), isNull);
        expect(await container.read(accountsProvider.future), isEmpty);
        expect(
          container.read(keyringFallbackNoticeProvider),
          contains(KeyringFallbackNotice.signInBlocked),
        );
        expect(keyring.data['accounts'], '[]');
      },
    );

    test(
      'an account merge verifies removal state before replacing keyring accounts',
      () async {
        final keyringAccount = _userAccount('a', 'a-token');
        final fileAccount = _userAccount('c', 'c-token');
        final originalKeyringAccounts = jsonEncode([keyringAccount.toJson()]);
        final keyring = _FakeKeyring()
          ..data['accounts'] = originalKeyringAccounts
          ..data['accountRemovalFailures'] = jsonEncode([keyringAccount.id])
          ..unreadableKeys.add('accountRemovalFailures');
        final files = FileKeyValueStore(dir);
        await files.write(_flagFile, 'true');
        await files.write('accounts', jsonEncode([fileAccount.toJson()]));
        await files.write(_markerKey('accounts'), 'merge');
        await files.write('currentAccountId', fileAccount.id);
        await files.write(_markerKey('currentAccountId'), 'merge');
        final container = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(
              AccountStore(LinuxKeyringStore(keyring: keyring, files: files)),
            ),
          ],
        );
        addTearDown(container.dispose);

        await container.read(currentAccountProvider.notifier).restore();

        expect(container.read(currentAccountProvider), isNull);
        expect(await container.read(accountsProvider.future), isEmpty);
        expect(container.read(signInBlockedProvider), isTrue);
        expect(keyring.data['accounts'], originalKeyringAccounts);
        expect(
          await files.read('accounts'),
          jsonEncode([fileAccount.toJson()]),
        );
        expect(await files.read(_markerKey('accounts')), 'merge');
      },
    );

    test(
      'restore leaves replacement accounts unchanged when keyring removal state is unreadable',
      () async {
        final keyring = _FakeKeyring();
        final removed = _userAccount('a', 'a-token');
        final other = _userAccount('b', 'b-token');
        final added = _userAccount('c', 'c-token');
        final first = _launch(keyring, dir);
        await first.save([removed, other]);
        await first.markRemovalFailed(removed.id);
        await first.writeCurrentId(removed.id);
        final originalAccounts = keyring.data['accounts'];

        keyring.reachable = false;
        await first.save([removed, other, added]);
        await first.writeCurrentId(added.id);
        expect(
          await FileKeyValueStore(dir).read(_markerKey('accounts')),
          'replace',
        );
        expect(_fileExists(dir, _markerKey('accountRemovalFailures')), isFalse);

        keyring.reachable = true;
        keyring.unreadableKeys.add('accountRemovalFailures');
        final lifecycle = AccountCacheLifecycle();
        final failing = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(_launch(keyring, dir)),
            cacheLifecycleProvider.overrideWithValue(lifecycle),
          ],
        );
        addTearDown(failing.dispose);
        final failingAccounts = failing.listen(accountsProvider, (_, _) {});
        addTearDown(failingAccounts.close);

        await failing.read(currentAccountProvider.notifier).restore();
        expect(await failing.read(accountsProvider.future), isEmpty);
        await expectLater(
          failing.read(accountsProvider.notifier).upsert(added),
          throwsA(isA<CorruptProfileStateException>()),
        );
        expect(failing.read(currentAccountProvider), isNull);
        expect(keyring.data['accounts'], originalAccounts);
        expect(_fileExists(dir, 'accounts'), isTrue);
        expect(_fileExists(dir, _markerKey('accounts')), isTrue);

        keyring.unreadableKeys.clear();
        final recoveredLifecycle = AccountCacheLifecycle();
        final recovered = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(_launch(keyring, dir)),
            cacheLifecycleProvider.overrideWithValue(recoveredLifecycle),
          ],
        );
        addTearDown(recovered.dispose);

        await recovered.read(currentAccountProvider.notifier).restore();

        expect(_tokens(await recovered.read(accountsProvider.future)), [
          'a-token',
          'b-token',
          'c-token',
        ]);
        expect(recoveredLifecycle.isUsable(removed.id), isFalse);
        expect(recovered.read(currentAccountProvider)?.id, added.id);
        expect(_fileExists(dir, _markerKey('accounts')), isFalse);
      },
    );

    test(
      'a launch whose flag cannot be written uses the file store for its saves',
      () async {
        final keyring = _FakeKeyring();
        final notices = <KeyringFallbackNotice>[];
        final store = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: _FaultyFiles(FileKeyValueStore(dir), failWrite: {_flagFile}),
            onFallback: notices.add,
          ),
        );

        await store.save([_account('file-token')]);
        expect(keyring.data, isEmpty);
        expect(notices, [
          KeyringFallbackNotice.profileStorageUnavailable,
          KeyringFallbackNotice.usingFileStorage,
        ]);
        expect(_tokens(await store.load()), ['file-token']);

        final next = _launch(keyring, dir);
        expect(_tokens(await next.load()), ['file-token']);
        expect(keyring.data['accounts'], contains('file-token'));
        expect(_fileExists(dir, 'accounts'), isFalse);
      },
    );

    test(
      'a failed flag write keeps the existing file value when the keyring holds nothing',
      () async {
        await AccountStore(
          FileKeyValueStore(dir),
        ).save([_account('file-token')]);
        final keyring = _FakeKeyring();
        final store = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: _FaultyFiles(FileKeyValueStore(dir), failWrite: {_flagFile}),
          ),
        );

        expect(_tokens(await store.load()), ['file-token']);
        expect(keyring.data.containsKey('accounts'), isFalse);
        expect(_fileExists(dir, 'accounts'), isTrue);

        final next = _launch(keyring, dir);
        expect(_tokens(await next.load()), ['file-token']);
        expect(keyring.data['accounts'], contains('file-token'));
        expect(_fileExists(dir, 'accounts'), isFalse);
      },
    );

    test(
      'an unexpected error from the keyring probe propagates instead of falling back',
      () async {
        final store = AccountStore(
          LinuxKeyringStore(
            keyring: const _ErrorKeyring(),
            files: FileKeyValueStore(dir),
          ),
        );

        await expectLater(store.load(), throwsStateError);
        expect(_fileExists(dir, 'accounts'), isFalse);
      },
    );

    test('a truncated account list is logged without its token', () async {
      final logged = <String>[];
      final previous = debugPrint;
      debugPrint = (message, {wrapWidth}) => logged.add(message ?? '');
      addTearDown(() => debugPrint = previous);

      final keyring = _FakeKeyring();
      await _launch(keyring, dir).save([_userAccount('a', 'a-token')]);
      keyring.data['accounts'] =
          '[{"serverUrl":"https://keyring.example","token":"raw-unregistered-token"}x';
      keyring.reachable = false;
      await _launch(keyring, dir).save([_userAccount('c', 'c-token')]);
      keyring.reachable = true;
      await _launch(keyring, dir).load();

      final output = logged.join('\n');
      expect(output, contains('reconcile failed for accounts'));
      expect(output, isNot(contains('raw-unregistered-token')));
    });

    test(
      'an unflagged profile whose file copy matches the keyring is flagged before the file is removed',
      () async {
        final keyring = _FakeKeyring();
        keyring.data['accounts'] = jsonEncode([
          _userAccount('a', 'a-token').toJson(),
        ]);
        await AccountStore(
          FileKeyValueStore(dir),
        ).save([_userAccount('a', 'a-token')]);

        expect(_tokens(await _launch(keyring, dir).load()), ['a-token']);
        expect(_fileExists(dir, 'accounts'), isFalse);
        expect(_fileExists(dir, _flagFile), isTrue);

        keyring.reachable = false;
        final cold = _launch(keyring, dir);
        expect(await cold.load(), isEmpty);
        await cold.save([_userAccount('c', 'c-token')]);

        keyring.reachable = true;
        expect(_tokens(await _launch(keyring, dir).load()), [
          'a-token',
          'c-token',
        ]);
      },
    );

    test(
      'a keyring that stops right after the probe still serves the keyring accounts',
      () async {
        final keyring = _FakeKeyring();
        await _launch(keyring, dir).save([_userAccount('a', 'a-token')]);

        keyring.readsLeft = 1;
        expect(_tokens(await _launch(keyring, dir).load()), ['a-token']);
      },
    );

    test(
      'an empty account probe followed by unreadable removal state allows sign-in',
      () async {
        final keyring = _FakeKeyring();
        await _launch(keyring, dir).save([]);
        keyring.unreadableKeys.add('accountRemovalFailures');

        final lifecycle = AccountCacheLifecycle();
        final container = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(_launch(keyring, dir)),
            cacheLifecycleProvider.overrideWithValue(lifecycle),
          ],
        );
        addTearDown(container.dispose);

        expect(await container.read(accountsProvider.future), isEmpty);
        final account = _userAccount('c', 'c-token');
        await container.read(accountsProvider.notifier).upsert(account);
        await container.read(currentAccountProvider.notifier).select(account);

        expect(container.read(currentAccountProvider)?.id, account.id);

        keyring.unreadableKeys.clear();
        expect(_tokens(await _launch(keyring, dir).load()), ['c-token']);
      },
    );

    test(
      'a service that stops between migrated keys keeps the remaining legacy files served',
      () async {
        final files = FileKeyValueStore(dir);
        await AccountStore(files).save([_account('file-token')]);
        await files.write('currentAccountId', 'https://keyring.example#u1');
        final keyring = _FakeKeyring()..readsLeft = 3;

        final outage = _launch(keyring, dir);
        expect(_tokens(await outage.load()), ['file-token']);
        expect(await outage.readCurrentId(), 'https://keyring.example#u1');

        keyring.readsLeft = -1;
        final next = _launch(keyring, dir);
        expect(_tokens(await next.load()), ['file-token']);
        expect(await next.readCurrentId(), 'https://keyring.example#u1');
        expect(_fileExists(dir, 'accounts'), isFalse);
        expect(_fileExists(dir, 'currentAccountId'), isFalse);
      },
    );

    test(
      'a removal whose marker kind cannot be read leaves the current account in place',
      () async {
        await FileKeyValueStore(
          dir,
        ).write('currentAccountId', 'https://keyring.example#u1');
        final store = AccountStore(
          LinuxKeyringStore(
            keyring: _FakeKeyring(reachable: false),
            files: _FaultyFiles(
              FileKeyValueStore(dir),
              failRead: {_markerKey('currentAccountId')},
            ),
          ),
        );

        await expectLater(store.writeCurrentId(null), throwsException);
        expect(
          await FileKeyValueStore(dir).read('currentAccountId'),
          'https://keyring.example#u1',
        );
      },
    );

    test(
      'with no home directory, startup reads no keyring account and writes no current account id',
      () async {
        final keyring = _FakeKeyring();
        await _launch(keyring, dir).save([_userAccount('a', 'a-token')]);
        await _launch(
          keyring,
          dir,
        ).writeCurrentId('https://keyring.example#u1');

        final store = AccountStore(
          linuxKeyValueStore(home: null, keyring: keyring),
        );
        expect(await store.load(), isEmpty);
        expect(await store.readCurrentId(), isNull);
      },
    );

    test(
      'with a home directory, Linux keeps accounts in the keyring',
      () async {
        final keyring = _FakeKeyring();
        final store = AccountStore(
          linuxKeyValueStore(home: dir.parent.path, keyring: keyring),
        );

        await store.save([_account('keyring-token')]);
        expect(keyring.data['accounts'], contains('keyring-token'));
        expect(_fileExists(dir, 'accounts'), isFalse);
      },
    );

    test(
      'a failed key does not stop the later keys from reconciling',
      () async {
        await AccountStore(
          FileKeyValueStore(dir),
        ).save([_account('file-token')]);
        await FileKeyValueStore(dir).write('accountRemovalFailures', '["X"]');
        final keyring = _FakeKeyring(corruptKeys: {'accounts'});

        final store = _launch(keyring, dir);
        expect(await store.loadRemovalFailures(), {'X'});
      },
    );

    test(
      'a replace-marked value the keyring holds is served when the file copy cannot be removed',
      () async {
        final keyring = _FakeKeyring();
        await _launch(keyring, dir).save([_userAccount('k', 'keyring-token')]);

        final outage = _launch(keyring, dir);
        expect(_tokens(await outage.load()), ['keyring-token']);
        keyring.reachable = false;
        await outage.save([_userAccount('f', 'file-token')]);

        keyring.reachable = true;
        final failing = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: _FaultyFiles(
              FileKeyValueStore(dir),
              failDelete: {'accounts'},
            ),
          ),
        );
        expect(_tokens(await failing.load()), ['file-token']);
        expect(keyring.data['accounts'], contains('file-token'));
        expect(_fileExists(dir, _markerKey('accounts')), isFalse);

        final next = _launch(keyring, dir);
        expect(_tokens(await next.load()), ['file-token']);
        expect(_fileExists(dir, 'accounts'), isFalse);
      },
    );

    test(
      'a failed marker write leaves the file token, and the next launch serves it when the keyring corrupts writes and cannot delete',
      () async {
        await AccountStore(
          FileKeyValueStore(dir),
        ).save([_account('file-token')]);
        final keyring = _FakeKeyring(corruptWrites: true, deletesFail: true);
        final failing = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: _FaultyFiles(
              FileKeyValueStore(dir),
              failWrite: {_markerKey('accounts')},
            ),
          ),
        );
        expect(_tokens(await failing.load()), ['file-token']);
        expect(keyring.data.containsKey('accounts'), isFalse);

        final next = _launch(keyring, dir);
        expect(_tokens(await next.load()), ['file-token']);
        expect(_fileExists(dir, 'accounts'), isTrue);
        expect(_fileExists(dir, _markerKey('accounts')), isTrue);
      },
    );

    test(
      'an unexpected keyring write error propagates instead of falling back',
      () async {
        final store = AccountStore(
          LinuxKeyringStore(
            keyring: const _WriteErrorKeyring(),
            files: FileKeyValueStore(dir),
          ),
        );

        await expectLater(
          store.save([_account('file-token')]),
          throwsStateError,
        );
        expect(_fileExists(dir, 'accounts'), isFalse);
      },
    );

    test(
      'a merge keeps the file entry for an account the keyring also holds, in the keyring position',
      () async {
        final keyring = _FakeKeyring();
        await _launch(
          keyring,
          dir,
        ).save([_account('keyring-token'), _userAccount('b', 'b-token')]);

        keyring.reachable = false;
        final cold = _launch(keyring, dir);
        expect(await cold.load(), isEmpty);
        await cold.save([_account('file-token')]);

        keyring.reachable = true;
        final next = _launch(keyring, dir);
        expect(_tokens(await next.load()), ['file-token', 'b-token']);
        expect(_fileExists(dir, 'accounts'), isFalse);
      },
    );

    test('a merge unions the keyring and file removal failures', () async {
      final keyring = _FakeKeyring();
      await _launch(keyring, dir).markRemovalFailed('X');

      keyring.reachable = false;
      await _launch(keyring, dir).markRemovalFailed('Y');

      keyring.reachable = true;
      expect(await _launch(keyring, dir).loadRemovalFailures(), {'X', 'Y'});
    });

    test(
      'a failed staged removal merge keeps its verified union for startup',
      () async {
        final accountA = _userAccount('a', 'a-token');
        final accountB = _userAccount('b', 'b-token');
        final keyring = _FakeKeyring()
          ..data['accounts'] = jsonEncode([
            accountA.toJson(),
            accountB.toJson(),
          ])
          ..data['currentAccountId'] = accountB.id
          ..data['accountRemovalFailures'] = jsonEncode([accountA.id])
          ..data['accountRemovalFailures.premerge'] = jsonEncode([accountA.id])
          ..unwritableKeys.add('accountRemovalFailures');
        final files = FileKeyValueStore(dir);
        await files.write(_flagFile, 'true');
        await files.write('accountRemovalFailures', jsonEncode([]));
        await files.write(_markerKey('accountRemovalFailures'), 'merge');
        await files.write(
          'staged.accountRemovalFailures',
          'accountRemovalFailures',
        );
        final lifecycle = AccountCacheLifecycle();
        final container = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(
              AccountStore(LinuxKeyringStore(keyring: keyring, files: files)),
            ),
            cacheLifecycleProvider.overrideWithValue(lifecycle),
          ],
        );
        addTearDown(container.dispose);

        await container.read(currentAccountProvider.notifier).restore();

        expect(_tokens(await container.read(accountsProvider.future)), [
          'a-token',
          'b-token',
        ]);
        expect(container.read(currentAccountProvider)?.id, accountB.id);
        expect(lifecycle.isUsable(accountA.id), isFalse);
        expect(lifecycle.isUsable(accountB.id), isTrue);
        expect(
          await files.read(_markerKey('accountRemovalFailures')),
          'merge',
        );
        expect(
          await files.read('staged.accountRemovalFailures'),
          'accountRemovalFailures',
        );
        expect(
          keyring.data['accountRemovalFailures'],
          jsonEncode([accountA.id]),
        );
        expect(
          keyring.data['accountRemovalFailures.premerge'],
          jsonEncode([accountA.id]),
        );
      },
    );

    test(
      'a malformed merge-marked removal value fails closed after a keyring read',
      () async {
        final keyring = _FakeKeyring()
          ..data['accountRemovalFailures'] = jsonEncode(['A']);
        final files = FileKeyValueStore(dir);
        await files.write(_flagFile, 'true');
        final storage = LinuxKeyringStore(keyring: keyring, files: files);
        final store = AccountStore(storage);

        expect(await store.loadRemovalFailures(), {'A'});
        await files.write('accountRemovalFailures', 'malformed');
        await files.write(_markerKey('accountRemovalFailures'), 'merge');
        keyring.unreadableKeys.add('unrelated');
        expect(await storage.read('unrelated'), isNull);

        await expectLater(
          store.loadRemovalFailures(),
          throwsA(isA<CorruptProfileStateException>()),
        );
      },
    );

    test(
      'a failed removal merge keeps keyring pending failures in the next read',
      () async {
        final keyring = _FakeKeyring()
          ..data['accountRemovalFailures'] = jsonEncode(['A']);
        final files = FileKeyValueStore(dir);
        final store = LinuxKeyringStore(keyring: keyring, files: files);

        expect(await store.read('accountRemovalFailures'), jsonEncode(['A']));

        await files.write('accountRemovalFailures', jsonEncode([]));
        await files.write(_markerKey('accountRemovalFailures'), 'merge');
        keyring.unwritableKeys.add('accountRemovalFailures');

        await expectLater(
          store.write('accountRemovalFailures', jsonEncode(['B'])),
          throwsA(isA<ProfileStateUnavailableException>()),
        );

        expect(
          jsonDecode((await store.read('accountRemovalFailures'))!),
          contains('A'),
        );
      },
    );

    test(
      'a failed staged removal merge keeps its snapshot removal retryable',
      () async {
        final accountA = _userAccount('a', 'a-token');
        final accountB = _userAccount('b', 'b-token');
        final keyring = _FakeKeyring();
        final seed = _launch(keyring, dir);
        await seed.save([accountA, accountB]);
        await seed.writeCurrentId(accountB.id);
        await seed.markRemovalFailed(accountA.id);

        final files = FileKeyValueStore(dir);
        await files.write('accountRemovalFailures', jsonEncode([]));
        await files.write(_markerKey('accountRemovalFailures'), 'merge');
        await files.write(
          'staged.accountRemovalFailures',
          'accountRemovalFailures',
        );
        keyring.data['accountRemovalFailures.premerge'] = jsonEncode([
          accountA.id,
        ]);
        keyring.unwritableKeys.add('accountRemovalFailures');
        final recovering = _launch(keyring, dir);

        expect(_tokens(await recovering.load()), ['a-token', 'b-token']);
        expect(await recovering.loadRemovalFailures(), {accountA.id});
        await expectLater(
          recovering.clearRemovalFailed(accountA.id),
          throwsA(isA<ProfileStateUnavailableException>()),
        );
        expect(await files.read('accountRemovalFailures'), jsonEncode([]));
        expect(await files.read(_markerKey('accountRemovalFailures')), 'merge');

        keyring.unwritableKeys.clear();
        final restarted = _launch(keyring, dir);
        expect(await restarted.loadRemovalFailures(), {accountA.id});
        await restarted.clearRemovalFailed(accountA.id);
        expect(await _launch(keyring, dir).loadRemovalFailures(), isEmpty);
      },
    );

    test(
      'a failed removal merge marker clear lets a file-only intent be retried',
      () async {
        final accountA = _userAccount('a', 'a-token');
        final accountC = _userAccount('c', 'c-token');
        final keyring = _FakeKeyring();
        final seed = _launch(keyring, dir);
        await seed.save([accountA]);
        await seed.markRemovalFailed(accountA.id);

        keyring.reachable = false;
        final outage = _launch(keyring, dir);
        await outage.save([accountC]);
        await outage.markRemovalFailed(accountC.id);

        keyring.reachable = true;
        final files = _FaultyFiles(
          FileKeyValueStore(dir),
          failDelete: {_markerKey('accountRemovalFailures')},
        );
        final recovering = AccountStore(
          LinuxKeyringStore(keyring: keyring, files: files),
        );

        await recovering.load();

        expect(
          keyring.data['accounts'],
          allOf(contains('a-token'), contains('c-token')),
        );
        expect(await files.read(_markerKey('accounts')), isNull);
        expect(
          await files.read(_markerKey('accountRemovalFailures')),
          'merge',
        );
        expect(
          await recovering.loadRemovalFailures(),
          {accountA.id, accountC.id},
        );

        await recovering.clearRemovalFailed(accountC.id);

        expect(await recovering.loadRemovalFailures(), {accountA.id});
        expect(
          await FileKeyValueStore(dir).read('accountRemovalFailures'),
          jsonEncode([accountA.id]),
        );
        expect(
          await _launch(keyring, dir).loadRemovalFailures(),
          {accountA.id},
        );
      },
    );

    test(
      'an unreadable flag counts as set, so an unmarked file copy is not served during an outage',
      () async {
        await AccountStore(
          FileKeyValueStore(dir),
        ).save([_account('file-token')]);
        final keyring = _FakeKeyring(reachable: false);
        final store = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: _FaultyFiles(FileKeyValueStore(dir), failRead: {_flagFile}),
          ),
        );

        expect(await store.load(), isEmpty);
        expect(_fileExists(dir, 'accounts'), isTrue);
      },
    );

    test(
      'an unflagged delete with the keyring down records a marker on a real file store',
      () async {
        final keyring = _FakeKeyring(reachable: false);
        final store = _launch(keyring, dir);

        await store.writeCurrentId(null);
        expect(_fileExists(dir, _markerKey('currentAccountId')), isTrue);
        expect(await store.readCurrentId(), isNull);
      },
    );

    test(
      'an unflagged delete of a file value with the keyring down keeps its marker',
      () async {
        await FileKeyValueStore(
          dir,
        ).write('currentAccountId', 'https://keyring.example#u1');
        final keyring = _FakeKeyring(reachable: false);
        final store = _launch(keyring, dir);

        await store.writeCurrentId(null);
        expect(_fileExists(dir, 'currentAccountId'), isFalse);
        expect(_fileExists(dir, _markerKey('currentAccountId')), isTrue);
      },
    );

    test(
      'with no home directory and no keyring, removing the current account completes',
      () async {
        final store = AccountStore(
          linuxKeyValueStore(
            home: null,
            keyring: _FakeKeyring(reachable: false),
          ),
        );

        await store.writeCurrentId(null);
        expect(await store.readCurrentId(), isNull);
      },
    );

    test(
      'a merge whose main read-back differs keeps the staged account and the file account',
      () async {
        final keyring = _FakeKeyring();
        await _launch(keyring, dir).save([_userAccount('a', 'a-token')]);

        keyring.reachable = false;
        await _launch(keyring, dir).save([_userAccount('c', 'c-token')]);

        final corrupt = _FakeKeyring(corruptKeys: {'accounts'})
          ..data.addAll(keyring.data);
        await _launch(corrupt, dir).load();

        final repaired = _FakeKeyring()..data.addAll(corrupt.data);
        expect(_tokens(await _launch(repaired, dir).load()), [
          'a-token',
          'c-token',
        ]);
        expect(_fileExists(dir, 'accounts'), isFalse);
        expect(_fileExists(dir, _markerKey('accounts')), isFalse);
      },
    );

    test(
      'a merge whose pre-merge copy fails its read-back leaves the main keyring value untouched',
      () async {
        final keyring = _FakeKeyring();
        await _launch(keyring, dir).save([_userAccount('a', 'a-token')]);

        keyring.reachable = false;
        await _launch(keyring, dir).save([_userAccount('c', 'c-token')]);

        final corrupt = _FakeKeyring(corruptKeys: {'accounts.premerge'})
          ..data.addAll(keyring.data);
        await _launch(corrupt, dir).load();
        expect(corrupt.data['accounts'], contains('a-token'));
        expect(_fileExists(dir, _markerKey('accounts')), isTrue);

        final repaired = _FakeKeyring()..data.addAll(corrupt.data);
        expect(_tokens(await _launch(repaired, dir).load()), [
          'a-token',
          'c-token',
        ]);
      },
    );

    test(
      'a merge whose marker clear fails, then a removal in that launch, does not bring the removed account back',
      () async {
        final keyring = _FakeKeyring();
        await _launch(keyring, dir).save([_userAccount('a', 'a-token')]);

        keyring.reachable = false;
        await _launch(keyring, dir).save([_userAccount('c', 'c-token')]);
        keyring.reachable = true;

        final failing = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: _FaultyFiles(
              FileKeyValueStore(dir),
              failDelete: {_markerKey('accounts')},
            ),
          ),
        );
        expect(_tokens(await failing.load()), ['c-token']);
        await failing.save([]);

        keyring.reachable = true;
        expect(_tokens(await _launch(keyring, dir).load()), ['a-token']);
        expect(keyring.data['accounts'], isNot(contains('c-token')));
      },
    );

    test(
      'a committed merge with failed stage cleanup makes later removal replace the keyring list',
      () async {
        final keyring = _FakeKeyring();
        final accountA = _userAccount('a', 'a-token');
        final accountC = _userAccount('c', 'c-token');
        await _launch(keyring, dir).save([accountA]);

        keyring.reachable = false;
        await _launch(keyring, dir).save([accountC]);
        keyring.reachable = true;

        final files = _FailFirstFileDelete(
          FileKeyValueStore(dir),
          'staged.accounts',
        );
        final failing = AccountStore(
          LinuxKeyringStore(keyring: keyring, files: files),
        );
        expect(_tokens(await failing.load()), ['a-token', 'c-token']);

        await failing.save([accountA]);
        expect(await files.read(_markerKey('accounts')), 'replace');

        final next = _launch(keyring, dir);
        expect(_tokens(await next.load()), ['a-token']);
        expect(keyring.data['accounts'], isNot(contains('c-token')));
      },
    );

    test(
      'a merge of the current account whose marker clear fails keeps the keyring account current',
      () async {
        final keyring = _FakeKeyring();
        await _launch(keyring, dir).save([_userAccount('a', 'a-token')]);
        await _launch(keyring, dir).writeCurrentId('https://keyring.example#a');

        keyring.reachable = false;
        await _launch(keyring, dir).writeCurrentId('https://keyring.example#c');
        keyring.reachable = true;

        final failing = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: _FaultyFiles(
              FileKeyValueStore(dir),
              failDelete: {_markerKey('currentAccountId')},
            ),
          ),
        );
        expect(await failing.readCurrentId(), 'https://keyring.example#c');
        await failing.writeCurrentId(null);

        keyring.reachable = true;
        expect(
          await _launch(keyring, dir).readCurrentId(),
          'https://keyring.example#a',
        );
      },
    );

    test(
      'expiry prunes a file-only account when the accounts probe is the last keyring read',
      () async {
        final accountA = _userAccount('a', 'a-token');
        final accountC = _userAccount('c', 'c-token');
        final keyring = _FakeKeyring()
          ..data['accounts'] = jsonEncode([accountA.toJson()])
          ..readsLeft = 1;
        final files = FileKeyValueStore(dir);
        await files.write(_flagFile, 'true');
        await files.write('accounts', jsonEncode([accountC.toJson()]));
        await files.write(_markerKey('accounts'), 'merge');
        final store = AccountStore(
          LinuxKeyringStore(keyring: keyring, files: files),
        );
        final container = ProviderContainer(
          overrides: [accountStoreProvider.overrideWithValue(store)],
        );
        addTearDown(container.dispose);

        expect(_tokens(await container.read(accountsProvider.future)), [
          'c-token',
        ]);
        expect(store.shouldPruneExpiredAccounts, isTrue);
        await container.read(currentAccountProvider.notifier).select(accountC);
        await container
            .read(currentAccountProvider.notifier)
            .expireIfCurrent(accountC);
        expect(await container.read(accountsProvider.future), isEmpty);

        keyring.readsLeft = -1;
        expect(_tokens(await _launch(keyring, dir).load()), ['a-token']);
        expect(keyring.data['accounts'], isNot(contains('c-token')));
      },
    );

    test(
      'expiry prunes a partial list after the merge marker delete fails',
      () async {
        final accountA = _userAccount('a', 'a-token');
        final accountC = _userAccount('c', 'c-token');
        final keyring = _FakeKeyring()
          ..data['accounts'] = jsonEncode([accountA.toJson()]);
        final rawFiles = FileKeyValueStore(dir);
        await rawFiles.write(_flagFile, 'true');
        await rawFiles.write('accounts', jsonEncode([accountC.toJson()]));
        await rawFiles.write(_markerKey('accounts'), 'merge');
        await rawFiles.write('currentAccountId', accountC.id);
        await rawFiles.write(_markerKey('currentAccountId'), 'replace');
        final store = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: _FailFirstFileDelete(rawFiles, _markerKey('accounts')),
          ),
        );
        final container = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(store),
            envelopeCacheProvider.overrideWithValue(_NoopEnvelopeCache()),
            imageCacheProvider.overrideWithValue(_NoopImageCache()),
          ],
        );
        addTearDown(container.dispose);

        await container.read(currentAccountProvider.notifier).restore();
        expect(container.read(currentAccountProvider)?.id, accountC.id);
        expect(store.shouldPruneExpiredAccounts, isTrue);

        await container
            .read(currentAccountProvider.notifier)
            .expireIfCurrent(accountC);
        expect(await container.read(accountsProvider.future), isEmpty);

        expect(
          (await _launch(keyring, dir).load()).map((account) => account.id),
          [accountA.id],
        );
      },
    );

    test(
      'a leftover pre-merge copy with no merge in progress is deleted and never listed',
      () async {
        final keyring = _FakeKeyring();
        await _launch(keyring, dir).save([_userAccount('a', 'a-token')]);
        keyring.data['accounts.premerge'] = jsonEncode([
          _userAccount('z', 'z-token').toJson(),
        ]);

        expect(_tokens(await _launch(keyring, dir).load()), ['a-token']);
        expect(keyring.data.containsKey('accounts.premerge'), isFalse);
      },
    );

    test(
      'a no-op pre-merge delete falls back until a restart removes the snapshot',
      () async {
        final keyring = _FakeKeyring();
        await _launch(keyring, dir).save([_userAccount('a', 'a-token')]);

        keyring.reachable = false;
        await _launch(keyring, dir).save([_userAccount('c', 'c-token')]);
        keyring.reachable = true;
        keyring.noOpDeletes.add('accounts.premerge');

        final firstNotices = <KeyringFallbackNotice>[];
        expect(
          _tokens(
            await _launch(keyring, dir, onFallback: firstNotices.add).load(),
          ),
          ['a-token', 'c-token'],
        );
        expect(firstNotices, contains(KeyringFallbackNotice.usingFileStorage));
        expect(keyring.data.containsKey('accounts.premerge'), isTrue);

        final retryNotices = <KeyringFallbackNotice>[];
        expect(
          _tokens(
            await _launch(keyring, dir, onFallback: retryNotices.add).load(),
          ),
          ['a-token', 'c-token'],
        );
        expect(retryNotices, contains(KeyringFallbackNotice.usingFileStorage));

        keyring.noOpDeletes.clear();
        final recoveredNotices = <KeyringFallbackNotice>[];
        expect(
          _tokens(
            await _launch(
              keyring,
              dir,
              onFallback: recoveredNotices.add,
            ).load(),
          ),
          ['a-token', 'c-token'],
        );
        expect(keyring.data.containsKey('accounts.premerge'), isFalse);
        expect(
          recoveredNotices,
          isNot(contains(KeyringFallbackNotice.usingFileStorage)),
        );
      },
    );

    test(
      'a failed leftover cleanup keeps the keyring inactive for the launch',
      () async {
        final keyring = _FakeKeyring();
        await _launch(keyring, dir).save([_userAccount('a', 'a-token')]);
        keyring.data['accounts.premerge'] = 'stale';
        keyring.undeletableKeys.add('accounts.premerge');
        final notices = <KeyringFallbackNotice>[];
        final store = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: FileKeyValueStore(dir),
            onFallback: notices.add,
          ),
        );
        keyring.touched.clear();

        await store.writeCurrentId('https://keyring.example#a');

        expect(notices, contains(KeyringFallbackNotice.usingFileStorage));
        expect(
          keyring.touched.where((call) => call.startsWith('write ')),
          isEmpty,
        );
        expect(_fileExists(dir, 'currentAccountId'), isTrue);
        expect(
          await FileKeyValueStore(dir).read('fallback.currentAccountId'),
          'merge',
        );
      },
    );

    test(
      'a non-string orphan pre-merge value is deleted before restoring the current account',
      () async {
        final account = _userAccount('a', 'a-token');
        final keyring = _FakeKeyring()
          ..data['accounts'] = jsonEncode([account.toJson()])
          ..data['currentAccountId'] = account.id
          ..nonStringKeys.add('accounts.premerge');
        await FileKeyValueStore(dir).write(_flagFile, 'true');
        final store = _launch(keyring, dir);

        expect(_tokens(await store.load()), ['a-token']);
        expect(await store.readCurrentId(), account.id);
        expect(await store.loadRemovalFailures(), isEmpty);
        expect(keyring.nonStringKeys, isNot(contains('accounts.premerge')));
        expect(keyring.touched, contains('delete accounts.premerge'));
        expect(keyring.touched, isNot(contains('read accounts.premerge')));
      },
    );

    test(
      'a merge that clears the marker after an empty keyring is undone by a removal does not bring the earlier value back',
      () async {
        final keyring = _FakeKeyring();
        await _launch(keyring, dir).save([_userAccount('a', 'a-token')]);

        keyring.reachable = false;
        await _launch(keyring, dir).writeCurrentId('https://keyring.example#c');

        keyring.reachable = true;
        final failing = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: _FaultyFiles(
              FileKeyValueStore(dir),
              failDelete: {_markerKey('currentAccountId')},
            ),
          ),
        );
        await failing.writeCurrentId(null);

        expect(await _launch(keyring, dir).readCurrentId(), isNull);
        expect(keyring.data.containsKey('currentAccountId'), isFalse);
      },
    );

    test(
      'a merge that finished with its staged record left behind does not reuse the old pre-merge copy after a later sign-in',
      () async {
        final keyring = _FakeKeyring();
        await _launch(keyring, dir).save([_userAccount('a', 'a-token')]);

        keyring.reachable = false;
        await _launch(keyring, dir).save([_userAccount('c', 'c-token')]);

        keyring.reachable = true;
        keyring.undeletableKeys.add('accounts.premerge');
        final finished = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: _FaultyFiles(
              FileKeyValueStore(dir),
              failDelete: {'staged.accounts'},
            ),
          ),
        );
        expect(_tokens(await finished.load()), ['a-token', 'c-token']);
        expect(_fileExists(dir, 'staged.accounts'), isTrue);

        keyring.reachable = false;
        final cold = _launch(keyring, dir);
        expect(await cold.load(), isEmpty);
        await cold.save([_userAccount('d', 'd-token')]);

        keyring.reachable = true;
        expect(_tokens(await _launch(keyring, dir).load()), [
          'a-token',
          'c-token',
          'd-token',
        ]);
      },
    );

    test(
      'a failed truncated marker write restores the keyring-backed account state',
      () async {
        final keyring = _FakeKeyring();
        await _launch(keyring, dir).save([_userAccount('a', 'a-token')]);

        keyring.reachable = false;
        final cold = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: _TruncatingMarkerFiles(
              FileKeyValueStore(dir),
              dir,
              _markerKey('accounts'),
            ),
          ),
        );
        await expectLater(
          cold.save([_userAccount('c', 'c-token')]),
          throwsException,
        );

        keyring.reachable = true;
        expect(_tokens(await _launch(keyring, dir).load()), ['a-token']);
        expect(keyring.data['accounts'], contains('a-token'));
        expect(
          await FileKeyValueStore(dir).read(_markerKey('accounts')),
          isNull,
        );
        expect(await FileKeyValueStore(dir).read('accounts'), isNull);
      },
    );

    test(
      'a save the keyring does not hold is not reported as stored, and survives a restart',
      () async {
        final keyring = _FakeKeyring(corruptWrites: true);
        final store = _launch(keyring, dir);
        await store.save([_userAccount('a', 'a-token')]);
        expect(_tokens(await store.load()), ['a-token']);

        final restart = _launch(_FakeKeyring()..data.addAll(keyring.data), dir);
        expect(_tokens(await restart.load()), ['a-token']);
      },
    );

    test(
      'an unflagged upgrade whose stage read fails keeps the legacy accounts visible',
      () async {
        await AccountStore(
          FileKeyValueStore(dir),
        ).save([_account('file-token')]);
        final keyring = _FakeKeyring();
        final store = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: _FaultyFiles(
              FileKeyValueStore(dir),
              failRead: {'staged.currentAccountId'},
            ),
          ),
        );

        expect(_tokens(await store.load()), ['file-token']);
      },
    );

    test(
      'a cold-outage launch ignores an unreadable unmarked current account file',
      () async {
        final keyring = _FakeKeyring();
        await _launch(keyring, dir).save([_userAccount('a', 'a-token')]);
        await FileKeyValueStore(
          dir,
        ).write('currentAccountId', 'https://keyring.example#x');

        keyring.reachable = false;
        final store = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: _FaultyFiles(
              FileKeyValueStore(dir),
              failRead: {'currentAccountId'},
            ),
          ),
        );
        expect(await store.readCurrentId(), isNull);
        expect(await store.load(), isEmpty);
      },
    );

    test('an ordinary keyring load of truncated JSON logs no token', () async {
      final logged = <String>[];
      final previous = debugPrint;
      debugPrint = (message, {wrapWidth}) => logged.add(message ?? '');
      addTearDown(() => debugPrint = previous);

      final keyring = _FakeKeyring();
      keyring.data['accounts'] =
          '[{"serverUrl":"https://keyring.example","token":"raw-unregistered-token"}x';
      await expectLater(
        _launch(keyring, dir).load(),
        throwsA(isA<CorruptProfileStateException>()),
      );

      expect(logged.join('\n'), isNot(contains('raw-unregistered-token')));
    });

    test(
      'a launch whose removal state cannot be read in full opens no account and leaves the keyring accounts unchanged',
      () async {
        final logged = <String>[];
        final previous = debugPrint;
        debugPrint = (message, {wrapWidth}) => logged.add(message ?? '');
        addTearDown(() => debugPrint = previous);
        final keyring = _FakeKeyring();
        final first = _launch(keyring, dir);
        await first.save([_account('a-token')]);
        await first.markRemovalFailed('https://keyring.example#u1');
        await first.writeCurrentId('https://keyring.example#u1');
        final original = keyring.data['accounts'];

        keyring.unreadableKeys.add('accountRemovalFailures');
        final failing = _launch(keyring, dir);
        expect(_tokens(await failing.load()), ['a-token']);
        await expectLater(
          failing.loadRemovalFailures(),
          throwsA(isA<CorruptProfileStateException>()),
        );
        expect(
          logged.join('\n'),
          contains('removal state unavailable failed for accountRemovalFailures'),
        );
        expect(keyring.data['accounts'], original);

        keyring.unreadableKeys.clear();
        expect(await _launch(keyring, dir).loadRemovalFailures(), {
          'https://keyring.example#u1',
        });
      },
    );

    test(
      'restore fails closed when removal state is unreadable after a replace probe',
      () async {
        final keyring = _FakeKeyring();
        final accountA = _userAccount('a', 'a-token');
        final accountC = _userAccount('c', 'c-token');
        final seed = _launch(keyring, dir);
        await seed.save([accountA]);
        await seed.markRemovalFailed(accountA.id);
        await seed.writeCurrentId(accountA.id);

        final files = FileKeyValueStore(dir);
        await files.write(
          'accounts',
          jsonEncode([accountA.toJson(), accountC.toJson()]),
        );
        await files.write(_markerKey('accounts'), 'replace');
        await files.write('currentAccountId', accountA.id);
        await files.write(_markerKey('currentAccountId'), 'replace');
        await keyring.write('accounts.premerge', 'stale snapshot');
        keyring.readsLeft = 0;

        final container = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(_launch(keyring, dir)),
          ],
        );
        addTearDown(container.dispose);

        await container.read(currentAccountProvider.notifier).restore();
        expect(container.read(currentAccountProvider), isNull);
        expect(await container.read(accountsProvider.future), isEmpty);
        await expectLater(
          container.read(accountsProvider.notifier).upsert(accountC),
          throwsA(isA<CorruptProfileStateException>()),
        );
      },
    );

    test(
      'restore blocks a legacy file account after migration when removal state is unreadable',
      () async {
        final files = FileKeyValueStore(dir);
        final account = _userAccount('legacy', 'legacy-token');
        await AccountStore(files).save([account]);
        await files.write('currentAccountId', account.id);
        final keyring = _FakeKeyring()
          ..unreadableKeys.add('accountRemovalFailures');

        final container = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(_launch(keyring, dir)),
          ],
        );
        addTearDown(container.dispose);

        await container.read(currentAccountProvider.notifier).restore();

        expect(container.read(currentAccountProvider), isNull);
        expect(await container.read(accountsProvider.future), isEmpty);
        expect(
          container.read(keyringFallbackNoticeProvider),
          contains(KeyringFallbackNotice.signInBlocked),
        );
      },
    );

    test(
      'a second instance on a profile the first holds touches no account key or keyring entry and shows the message',
      () async {
        final keyring = _FakeKeyring();
        await _launch(keyring, dir).save([_account('a-token')]);
        final table = _ProfileLockTable();

        final first = AccountStore(
          linuxKeyValueStore(
            home: dir.parent.path,
            keyring: keyring,
            lock: _FakeProfileLock(table),
          ),
        );
        expect(_tokens(await first.load()), ['a-token']);

        keyring.touched.clear();
        final second = AccountStore(
          linuxKeyValueStore(
            home: dir.parent.path,
            keyring: keyring,
            lock: _FakeProfileLock(table),
          ),
        );
        await expectLater(
          second.load(),
          throwsA(
            predicate((error) => error.toString().contains('already open')),
          ),
        );
        await expectLater(
          second.save([_account('b-token')]),
          throwsA(isA<AppAlreadyOpenException>()),
        );
        expect(keyring.touched, isEmpty);
        expect(_fileExists(dir, 'accounts'), isFalse);
      },
    );

    test(
      'a launch after the first instance has exited takes the lock and loads its accounts',
      () async {
        final keyring = _FakeKeyring();
        await _launch(keyring, dir).save([_account('a-token')]);
        final table = _ProfileLockTable();

        final firstLock = _FakeProfileLock(table);
        final first = AccountStore(
          linuxKeyValueStore(
            home: dir.parent.path,
            keyring: keyring,
            lock: firstLock,
          ),
        );
        expect(_tokens(await first.load()), ['a-token']);
        firstLock.release();

        final later = AccountStore(
          linuxKeyValueStore(
            home: dir.parent.path,
            keyring: keyring,
            lock: _FakeProfileLock(table),
          ),
        );
        expect(_tokens(await later.load()), ['a-token']);
      },
    );

    test(
      'a profile lock that fails for another reason fails the launch as a file-store failure does',
      () async {
        final keyring = _FakeKeyring();
        final store = AccountStore(
          linuxKeyValueStore(
            home: dir.parent.path,
            keyring: keyring,
            lock: _BrokenProfileLock(),
          ),
        );

        await expectLater(store.load(), throwsStateError);
        expect(keyring.touched, isEmpty);
      },
    );

    test(
      'a file write that cannot complete leaves the previous value in place',
      () async {
        final files = FileKeyValueStore(dir);
        await files.write('fallback.accounts', 'merge');
        Directory('${dir.path}/fallback.accounts.tmp').createSync();

        await expectLater(
          files.write('fallback.accounts', 'replace'),
          throwsA(isA<FileSystemException>()),
        );
        expect(await files.read('fallback.accounts'), 'merge');
      },
    );

    test(
      'a fallback save that cannot publish its marker keeps the staged merge intact',
      () async {
        final keyring = _FakeKeyring();
        await _launch(keyring, dir).save([_userAccount('a', 'a-token')]);
        keyring.reachable = false;
        await _launch(keyring, dir).save([_userAccount('c', 'c-token')]);

        keyring.reachable = true;
        keyring.unwritableKeys.add('accounts');
        final staged = _launch(keyring, dir);
        expect(_tokens(await staged.load()), ['c-token']);

        Directory('${dir.path}/fallback.accounts.tmp').createSync();
        await expectLater(
          staged.save([
            _userAccount('c', 'c-token'),
            _userAccount('d', 'd-token'),
          ]),
          throwsException,
        );

        Directory('${dir.path}/fallback.accounts.tmp').deleteSync();
        keyring.unwritableKeys.clear();
        expect(_tokens(await _launch(keyring, dir).load()), [
          'a-token',
          'c-token',
        ]);
      },
    );

    test(
      'a failed marker write and failed file rollback serve the previous value this launch',
      () async {
        final inner = FileKeyValueStore(dir);
        final oldAccount = _userAccount('a', 'old-token');
        await inner.write('accounts', jsonEncode([oldAccount.toJson()]));
        await inner.write(_markerKey('accounts'), 'replace');
        final notices = <KeyringFallbackNotice>[];
        final store = AccountStore(
          LinuxKeyringStore(
            keyring: _FakeKeyring(reachable: false),
            files: _FailMarkerAndRestoreFiles(inner, _markerKey('accounts')),
            onFallback: notices.add,
          ),
        );

        await expectLater(
          store.save([_userAccount('a', 'new-token')]),
          throwsA(isA<FileSystemException>()),
        );

        expect(_tokens(await store.load()), ['old-token']);
        expect(
          notices,
          contains(KeyringFallbackNotice.profileStorageUnavailable),
        );
      },
    );

    test(
      'a failed marker write and rollback restore the pre-save value on the next launch',
      () async {
        final inner = FileKeyValueStore(dir);
        final oldAccount = _userAccount('a', 'old-token');
        await inner.write('accounts', jsonEncode([oldAccount.toJson()]));
        final keyring = _FakeKeyring(reachable: false);
        final store = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: _FailMarkerAndRestoreFiles(inner, _markerKey('accounts')),
          ),
        );

        expect(_tokens(await store.load()), ['old-token']);
        await expectLater(
          store.save([_userAccount('a', 'new-token')]),
          throwsA(isA<FileSystemException>()),
        );

        expect(_tokens(await _launch(keyring, dir).load()), ['old-token']);
        expect(_fileExists(dir, 'rollback.accounts'), isFalse);
        keyring.reachable = true;
        expect(_tokens(await _launch(keyring, dir).load()), ['old-token']);
      },
    );

    test(
      'a failed recovery-record write leaves the account file untouched',
      () async {
        final inner = FileKeyValueStore(dir);
        final oldAccount = _userAccount('a', 'old-token');
        await inner.write('accounts', jsonEncode([oldAccount.toJson()]));
        final keyring = _FakeKeyring(reachable: false);
        final store = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: _FailMarkerAndRestoreFiles(
              inner,
              _markerKey('accounts'),
              failRollbackRecord: true,
            ),
          ),
        );

        expect(_tokens(await store.load()), ['old-token']);
        await expectLater(
          store.save([_userAccount('a', 'new-token')]),
          throwsA(isA<FileSystemException>()),
        );
        expect(_tokens(await store.load()), ['old-token']);
        expect(
          _tokens(await AccountStore(inner).load()),
          ['old-token'],
        );

        keyring.reachable = true;
        expect(_tokens(await _launch(keyring, dir).load()), ['old-token']);
      },
    );

    test(
      'a committed fallback write survives deferred recovery-record cleanup',
      () async {
        final inner = FileKeyValueStore(dir);
        await inner.write(
          'accounts',
          jsonEncode([_userAccount('a', 'old-token').toJson()]),
        );
        final keyring = _FakeKeyring(reachable: false);
        final files = _FailFirstFileDelete(inner, 'rollback.accounts');
        final store = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: files,
          ),
        );

        expect(_tokens(await store.load()), ['old-token']);
        await store.save([_userAccount('a', 'new-token')]);
        expect(await inner.read('rollback.accounts'), contains('committed'));

        keyring.reachable = true;
        expect(_tokens(await _launch(keyring, dir).load()), ['new-token']);
        expect(await inner.read('rollback.accounts'), isNull);
      },
    );

    test(
      'a failed committed-journal cleanup does not skip current-ID recovery',
      () async {
        final accountA = _userAccount('a', 'a-token');
        final accountB = _userAccount('b', 'b-token');
        final inner = FileKeyValueStore(dir);
        await inner.write(_flagFile, 'true');
        await inner.write(
          'accounts',
          jsonEncode([accountA.toJson(), accountB.toJson()]),
        );
        await inner.write(_markerKey('accounts'), 'replace');
        await inner.write('currentAccountId', accountB.id);
        await inner.write(_markerKey('currentAccountId'), 'replace');
        await inner.write('accountRemovalFailures', jsonEncode([]));
        await inner.write(_markerKey('accountRemovalFailures'), 'replace');
        await inner.write(
          'rollback.accounts',
          jsonEncode({'file': null, 'marker': null, 'state': 'committed'}),
        );
        await inner.write(
          'rollback.currentAccountId',
          jsonEncode({
            'file': accountA.id,
            'marker': 'replace',
            'state': 'pending',
          }),
        );
        final keyring = _FakeKeyring(reachable: false);
        final files = _FaultyFiles(
          inner,
          failDelete: {'rollback.accounts'},
        );
        final container = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(
              AccountStore(LinuxKeyringStore(keyring: keyring, files: files)),
            ),
          ],
        );
        addTearDown(container.dispose);

        await container.read(currentAccountProvider.notifier).restore();

        expect(container.read(currentAccountProvider)?.id, accountA.id);
        expect(
          (await container.read(accountsProvider.future)).map((a) => a.id),
          [accountA.id, accountB.id],
        );
        expect(await inner.read('currentAccountId'), accountA.id);
        expect(await inner.read('rollback.currentAccountId'), isNull);
        expect(await inner.read('rollback.accounts'), contains('committed'));
      },
    );

    test('a rollback record without a state fails closed', () async {
      final oldAccount = _userAccount('old', 'old-token');
      final currentAccount = _userAccount('current', 'current-token');
      final files = FileKeyValueStore(dir);
      await files.write('accounts', jsonEncode([currentAccount.toJson()]));
      await files.write(
        'rollback.accounts',
        jsonEncode({
          'file': jsonEncode([oldAccount.toJson()]),
          'marker': null,
        }),
      );
      final store = _launch(_FakeKeyring(reachable: false), dir);

      await expectLater(
        store.load(),
        throwsA(isA<ProfileStateUnavailableException>()),
      );

      expect(await files.read('accounts'), contains('current-token'));
      expect(await files.read('rollback.accounts'), isNotNull);
    });

    test(
      'an unreadable rollback does not hide an unflagged legacy account on sign-in',
      () async {
        final accountA = _userAccount('a', 'a-token');
        final accountC = _userAccount('c', 'c-token');
        final inner = FileKeyValueStore(dir);
        await inner.write('accounts', jsonEncode([accountA.toJson()]));
        final keyring = _FakeKeyring();
        final files = _FaultyFiles(
          inner,
          failRead: {'rollback.currentAccountId'},
        );
        final store = AccountStore(
          LinuxKeyringStore(keyring: keyring, files: files),
        );
        final container = ProviderContainer(
          overrides: [accountStoreProvider.overrideWithValue(store)],
        );
        addTearDown(container.dispose);

        expect(
          (await container.read(accountsProvider.future)).map((a) => a.id),
          [accountA.id],
        );
        await container.read(accountsProvider.notifier).upsert(accountC);

        keyring.reachable = true;
        expect(
          _tokens(await _launch(keyring, dir).load()),
          ['a-token', 'c-token'],
        );
      },
    );

    test(
      'failed cold-outage write and rollback keep an unmarked stale account invisible',
      () async {
        final inner = FileKeyValueStore(dir);
        await inner.write(_flagFile, 'true');
        await inner.write(
          'accounts',
          jsonEncode([_userAccount('stale', 'stale-token').toJson()]),
        );
        final keyring = _FakeKeyring(reachable: false);
        final store = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: _FailMarkerAndRestoreFiles(inner, _markerKey('accounts')),
          ),
        );
        expect(await store.load(), isEmpty);

        await expectLater(
          store.save([_userAccount('new', 'new-token')]),
          throwsA(isA<FileSystemException>()),
        );

        expect(await store.load(), isEmpty);
        expect(_tokens(await _launch(keyring, dir).load()), isEmpty);
      },
    );

    test(
      'failed cold-outage delete and rollback keep an unmarked stale account invisible',
      () async {
        final inner = FileKeyValueStore(dir);
        await inner.write(_flagFile, 'true');
        await inner.write(
          'accounts',
          jsonEncode([_userAccount('stale', 'stale-token').toJson()]),
        );
        final keyring = _FakeKeyring(reachable: false);
        final store = LinuxKeyringStore(
          keyring: keyring,
          files: _FailMarkerAndRestoreFiles(
            inner,
            _markerKey('accounts'),
            failAccountWriteNumber: 1,
          ),
        );
        expect(await store.read('accounts'), isNull);

        await expectLater(store.delete('accounts'), throwsException);

        expect(await store.read('accounts'), isNull);
        expect(_tokens(await _launch(keyring, dir).load()), isEmpty);
      },
    );

    test(
      'a temporary file a crash left behind is removed before the next launch reads the profile',
      () async {
        final keyring = _FakeKeyring();
        await _launch(keyring, dir).save([_userAccount('a', 'a-token')]);
        File('${dir.path}/accounts.tmp').writeAsStringSync(
          jsonEncode([_userAccount('c', 'crash-token').toJson()]),
        );

        expect(_tokens(await _launch(keyring, dir).load()), ['a-token']);
        expect(_fileExists(dir, 'accounts.tmp'), isFalse);
      },
    );

    test(
      'a temporary file that cannot be removed does not fail reads of the profile',
      () async {
        final files = FileKeyValueStore(dir);
        await files.write('fallback.accounts', 'merge');
        final temporary = File('${dir.path}/fallback.accounts.tmp')
          ..writeAsStringSync('stale');
        expect(_makeFileUndeletable(dir, temporary), isTrue);

        expect(await FileKeyValueStore(dir).read('fallback.accounts'), 'merge');
      },
      skip: !_canTestUndeletableFiles,
    );

    test(
      'removing temporary files fails while one cannot be removed, and succeeds once it can',
      () async {
        dir.createSync(recursive: true);
        final temporary = File('${dir.path}/fallback.accounts.tmp')
          ..writeAsStringSync('stale');
        expect(_makeFileUndeletable(dir, temporary), isTrue);

        final files = FileKeyValueStore(dir);
        await expectLater(
          files.removeTemporaryFiles(),
          throwsA(isA<FileSystemException>()),
        );
        expect(temporary.existsSync(), isTrue);

        expect(_makeDirectoryWritable(dir), isTrue);
        await files.removeTemporaryFiles();
        expect(_fileExists(dir, 'fallback.accounts.tmp'), isFalse);
      },
      skip: !_canTestUndeletableFiles,
    );

    test(
      'a stale temporary file that cannot be removed keeps the keyring out of that launch',
      () async {
        final keyring = _FakeKeyring();
        await _launch(keyring, dir).save([_userAccount('a', 'a-token')]);

        keyring.touched.clear();
        final stuck = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: _UncleanableTemporaryFiles(dir),
          ),
        );
        await stuck.save([
          _userAccount('a', 'a-token'),
          _userAccount('b', 'b-token'),
        ]);

        expect(
          keyring.touched.where((call) => call.startsWith('write')),
          isEmpty,
        );
        expect(_fileExists(dir, _markerKey('accounts')), isTrue);

        expect(_tokens(await _launch(keyring, dir).load()), [
          'a-token',
          'b-token',
        ]);
      },
    );

    test(
      'a file adapter without temporary cleanup support is rejected',
      () async {
        final store = AccountStore(
          LinuxKeyringStore(
            keyring: _FakeKeyring(),
            files: _FakeKeyring(),
          ),
        );

        await expectLater(store.load(), throwsStateError);
      },
    );

    test(
      'an unread current id after temp cleanup failure reports saved accounts unavailable',
      () async {
        final keyring = _FakeKeyring();
        final account = _userAccount('a', 'a-token');
        final initial = _launch(keyring, dir);
        await initial.save([account]);
        await initial.writeCurrentId(account.id);
        File('${dir.path}/accounts.tmp').writeAsStringSync('stale');

        final notices = <KeyringFallbackNotice>[];
        final failing = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: _UncleanableTemporaryFiles(dir),
            onFallback: notices.add,
          ),
        );

        expect(_tokens(await failing.load()), [account.token]);
        expect(await failing.readCurrentId(), isNull);
        expect(notices, [
          KeyringFallbackNotice.profileStorageUnavailable,
          KeyringFallbackNotice.savedAccountsUnavailable,
        ]);
      },
    );

    test(
      'a legacy file with an empty keyring stays readable when a stale temporary file cannot be removed',
      () async {
        dir.createSync(recursive: true);
        File('${dir.path}/accounts').writeAsStringSync(
          jsonEncode([_userAccount('a', 'a-token').toJson()]),
        );

        final keyring = _FakeKeyring();
        final stuck = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: _UncleanableTemporaryFiles(dir),
          ),
        );
        expect(_tokens(await stuck.load()), ['a-token']);

        await stuck.save([
          _userAccount('a', 'a-token'),
          _userAccount('b', 'b-token'),
        ]);

        expect(_tokens(await _launch(keyring, dir).load()), [
          'a-token',
          'b-token',
        ]);
      },
    );

    test(
      'an undeletable temporary file is logged by its file name and errno',
      () async {
        final logged = _captureDebugPrint();
        dir.createSync(recursive: true);
        final temporary = File('${dir.path}/fallback.accounts.tmp')
          ..writeAsStringSync('stale');
        expect(_makeFileUndeletable(dir, temporary), isTrue);

        await FileKeyValueStore(dir).read('fallback.accounts');

        final output = logged.join('\n');
        expect(output, contains('fallback.accounts.tmp'));
        expect(output, contains('FileSystemException('));
        expect(output, isNot(contains(dir.path)));
      },
      skip: !_canTestUndeletableFiles,
    );

    test(
      'a temporary file left by a failed write is logged when it cannot be removed',
      () async {
        final logged = _captureDebugPrint();
        dir.createSync(recursive: true);
        // A directory where the temporary file goes makes the write fail, and
        // a directory cannot be deleted as a file, so the cleanup fails too.
        Directory('${dir.path}/accounts.tmp').createSync();

        await expectLater(
          FileKeyValueStore(dir).write('accounts', 'token'),
          throwsA(isA<FileSystemException>()),
        );

        expect(logged.join('\n'), contains('accounts.tmp'));
      },
    );

    test(
      'a temporary file that cannot be removed is reported with its path and OS error',
      () async {
        dir.createSync(recursive: true);
        final temporary = File('${dir.path}/fallback.accounts.tmp')
          ..writeAsStringSync('stale');
        expect(_makeFileUndeletable(dir, temporary), isTrue);

        await expectLater(
          FileKeyValueStore(dir).removeTemporaryFiles(),
          throwsA(
            isA<FileSystemException>()
                .having(
                  (e) => e.path,
                  'path',
                  endsWith('fallback.accounts.tmp'),
                )
                .having((e) => e.osError, 'osError', isNotNull),
          ),
        );
      },
      skip: !_canTestUndeletableFiles,
    );

    test(
      'every undeletable temporary file is logged before the first is thrown',
      () async {
        final logged = _captureDebugPrint();
        dir.createSync(recursive: true);
        File('${dir.path}/one.tmp').writeAsStringSync('first');
        File('${dir.path}/two.tmp').writeAsStringSync('second');

        await expectLater(
          FileKeyValueStore(
            dir,
            deleteTemporaryFile: (file) async {
              throw FileSystemException('injected delete failure', file.path);
            },
          ).removeTemporaryFiles(),
          throwsA(
            isA<FileSystemException>().having(
              (error) => error.path,
              'path',
              anyOf(endsWith('one.tmp'), endsWith('two.tmp')),
            ),
          ),
        );

        final output = logged.join('\n');
        expect(output, contains('one.tmp'));
        expect(output, contains('two.tmp'));
      },
    );

    test(
      'restore keeps a staged account closed when removal snapshot staging fails',
      () async {
        final keyring = _FakeKeyring();
        final account = _userAccount('a', 'a-token');
        final seed = _launch(keyring, dir);
        await seed.save([account]);
        await seed.markRemovalFailed(account.id);
        await seed.writeCurrentId(account.id);

        final files = FileKeyValueStore(dir);
        keyring.data['accounts'] = '{corrupt main account list';
        keyring.data['accounts.premerge'] = jsonEncode([account.toJson()]);
        await files.write('accounts', jsonEncode([]));
        await files.write(_markerKey('accounts'), 'merge');
        await files.write('staged.accounts', 'accounts');
        await files.write(_markerKey('accountRemovalFailures'), 'merge');
        keyring.unwritableKeys.add('accountRemovalFailures.premerge');

        final lifecycle = AccountCacheLifecycle();
        final container = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(_launch(keyring, dir)),
            cacheLifecycleProvider.overrideWithValue(lifecycle),
          ],
        );
        addTearDown(container.dispose);

        await container.read(currentAccountProvider.notifier).restore();

        expect(container.read(currentAccountProvider)?.id, account.id);
        expect(lifecycle.isUsable(account.id), isFalse);
      },
    );

    test(
      'a malformed merge account preserves the keyring value and marker',
      () async {
        final keyring = _FakeKeyring();
        final account = _userAccount('a', 'a-token');
        await _launch(keyring, dir).save([account]);
        final original = keyring.data['accounts'];
        final files = FileKeyValueStore(dir);
        await files.write(
          'accounts',
          jsonEncode([
            {
              'serverUrl': account.serverUrl,
              'userId': account.userId,
              'displayName': account.displayName,
            },
          ]),
        );
        await files.write(_markerKey('accounts'), 'merge');
        await files.write('staged.accounts', 'accounts');
        await keyring.write('accounts.premerge', original!);
        final notices = <KeyringFallbackNotice>[];
        final store = _launch(keyring, dir, onFallback: notices.add);

        await expectLater(
          store.load(),
          throwsA(isA<CorruptProfileStateException>()),
        );
        expect(keyring.data['accounts'], original);
        expect(await files.read(_markerKey('accounts')), 'merge');
        expect(
          notices,
          contains(KeyringFallbackNotice.corruptProfileData),
        );
        expect(
          notices,
          isNot(contains(KeyringFallbackNotice.expiredAccountPruningFailed)),
        );
      },
    );

    test(
      'an expired cold-outage account is absent after the keyring returns',
      () async {
        final keyring = _FakeKeyring();
        final original = _userAccount('a', 'a-token');
        final expired = _userAccount('c', 'c-token');
        final seed = _launchLocked(keyring, dir);
        await seed.save([original]);
        await seed.writeCurrentId(original.id);

        keyring.reachable = false;
        final lifecycle = AccountCacheLifecycle();
        final outage = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(_launchLocked(keyring, dir)),
            cacheLifecycleProvider.overrideWithValue(lifecycle),
          ],
        );
        addTearDown(outage.dispose);

        expect(await outage.read(accountsProvider.future), isEmpty);
        await outage.read(accountsProvider.notifier).upsert(expired);
        await outage.read(currentAccountProvider.notifier).select(expired);
        await outage
            .read(currentAccountProvider.notifier)
            .expireIfCurrent(expired);

        keyring.reachable = true;
        final recovered = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(_launchLocked(keyring, dir)),
          ],
        );
        addTearDown(recovered.dispose);

        await recovered.read(currentAccountProvider.notifier).restore();

        expect(
          (await recovered.read(accountsProvider.future)).map((a) => a.id),
          [original.id],
        );
        expect(recovered.read(currentAccountProvider)?.id, original.id);
      },
    );

    test(
      'same-id expiry restores the keyring token and follows normal expiry',
      () async {
        final keyring = _FakeKeyring();
        final original = _userAccount('a', 't1');
        final expired = _userAccount('a', 't2');
        final seed = _launchLocked(keyring, dir);
        await seed.save([original]);
        await seed.writeCurrentId(original.id);

        keyring.reachable = false;
        final outage = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(
              _launchLocked(keyring, dir),
            ),
            cacheLifecycleProvider.overrideWithValue(AccountCacheLifecycle()),
          ],
        );
        addTearDown(outage.dispose);

        expect(await outage.read(accountsProvider.future), isEmpty);
        await outage.read(accountsProvider.notifier).upsert(expired);
        await outage.read(currentAccountProvider.notifier).select(expired);
        await outage
            .read(currentAccountProvider.notifier)
            .expireIfCurrent(expired);

        keyring.reachable = true;
        final recovered = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(
              _launchLocked(keyring, dir),
            ),
            cacheLifecycleProvider.overrideWithValue(AccountCacheLifecycle()),
          ],
        );
        addTearDown(recovered.dispose);

        await recovered.read(currentAccountProvider.notifier).restore();
        final restored = recovered.read(currentAccountProvider)!;
        expect(restored.id, original.id);
        expect(restored.token, 't1');

        await recovered
            .read(currentAccountProvider.notifier)
            .expireIfCurrent(restored);

        expect(recovered.read(authExpiredProvider), same(restored));
        expect(recovered.read(currentAccountProvider), isNull);
      },
    );

    test(
      'expiry prunes same-id file data while its merge marker remains',
      () async {
        final keyring = _FakeKeyring()
          ..data['accounts'] = jsonEncode([_userAccount('a', 't1').toJson()])
          ..data['currentAccountId'] = 'https://keyring.example#a'
          ..readsLeft = 1;
        final expired = _userAccount('a', 't2');
        final files = _FailNextTemporaryCleanup(dir);
        await files.write(_flagFile, 'true');
        await files.write(
          'accounts',
          jsonEncode([expired.toJson()]),
        );
        await files.write(_markerKey('accounts'), 'merge');
        await files.write('accountRemovalFailures', '[]');
        await files.write(_markerKey('accountRemovalFailures'), 'replace');
        files.failNextCleanup = true;

        final store = AccountStore(
          LinuxKeyringStore(keyring: keyring, files: files),
        );
        final container = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(store),
            cacheLifecycleProvider.overrideWithValue(AccountCacheLifecycle()),
          ],
        );
        addTearDown(container.dispose);

        expect(
          (await container.read(accountsProvider.future)).single.token,
          't2',
        );
        expect(store.shouldPruneExpiredAccounts, isTrue);
        await container.read(currentAccountProvider.notifier).select(expired);
        await container
            .read(currentAccountProvider.notifier)
            .expireIfCurrent(expired);

        keyring.readsLeft = -1;
        final recovered = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(_launch(keyring, dir)),
            cacheLifecycleProvider.overrideWithValue(AccountCacheLifecycle()),
          ],
        );
        addTearDown(recovered.dispose);

        await recovered.read(currentAccountProvider.notifier).restore();

        expect(
          (await recovered.read(
            accountsProvider.future,
          )).map((account) => account.token),
          ['t1'],
        );
        expect(recovered.read(currentAccountProvider)?.token, 't1');
      },
    );

    test(
      'expiry prunes file-only accounts when the keyring probe returns an empty list',
      () async {
        final expired = _userAccount('c', 'c-token');
        final keyring = _FakeKeyring()
          ..data['accounts'] = '[]'
          ..readsLeft = 1;
        final files = FileKeyValueStore(dir);
        await files.write(_flagFile, 'true');
        await files.write('accounts', jsonEncode([expired.toJson()]));
        await files.write(_markerKey('accounts'), 'merge');
        final store = AccountStore(
          LinuxKeyringStore(keyring: keyring, files: files),
        );
        final container = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(store),
            cacheLifecycleProvider.overrideWithValue(AccountCacheLifecycle()),
          ],
        );
        addTearDown(container.dispose);

        expect(
          (await container.read(accountsProvider.future)).map((a) => a.id),
          [expired.id],
        );
        expect(store.shouldPruneExpiredAccounts, isTrue);
        await container.read(currentAccountProvider.notifier).select(expired);
        await container
            .read(currentAccountProvider.notifier)
            .expireIfCurrent(expired);

        keyring.readsLeft = -1;
        final recovered = AccountStore(
          LinuxKeyringStore(keyring: keyring, files: FileKeyValueStore(dir)),
        );
        expect(await recovered.load(), isEmpty);
      },
    );

    test(
      'failed cold-outage expiry pruning still expires and reports the failure',
      () async {
        final logged = <String>[];
        final previous = debugPrint;
        debugPrint = (message, {wrapWidth}) => logged.add(message ?? '');
        addTearDown(() => debugPrint = previous);
        final keyring = _FakeKeyring();
        final original = _userAccount('a', 'a-token');
        final expired = _userAccount('c', 'c-token');
        final seed = _launch(keyring, dir);
        await seed.save([original]);
        await seed.writeCurrentId(original.id);

        keyring.reachable = false;
        final failedWrites = <String>{};
        final store = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: _FaultyFiles(
              FileKeyValueStore(dir),
              failWrite: failedWrites,
              writeFailure: FileSystemException(
                'file write failed',
                'accounts',
                OSError('permission denied', 13),
              ),
            ),
          ),
        );
        final container = ProviderContainer(
          overrides: [accountStoreProvider.overrideWithValue(store)],
        );
        addTearDown(container.dispose);

        expect(await container.read(accountsProvider.future), isEmpty);
        await container.read(accountsProvider.notifier).upsert(expired);
        await container.read(currentAccountProvider.notifier).select(expired);
        failedWrites.add('accounts');

        await container
            .read(currentAccountProvider.notifier)
            .expireIfCurrent(expired);

        expect(container.read(currentAccountProvider), isNull);
        expect(container.read(authExpiredProvider), same(expired));
        expect(
          container.read(keyringFallbackNoticeProvider),
          contains(KeyringFallbackNotice.expiredAccountPruningFailed),
        );
        expect(
          logged.join('\n'),
          contains(
            'CurrentAccountNotifier expired-account pruning failed: '
            'FileSystemException(13)',
          ),
        );
        expect((await store.load()).single.id, expired.id);
      },
    );

    test(
      'expiry deselects when an unexpected pruning error propagates',
      () async {
        final keyring = _FakeKeyring();
        final original = _userAccount('a', 'a-token');
        final expired = _userAccount('c', 'c-token');
        final seed = _launch(keyring, dir);
        await seed.save([original]);
        await seed.writeCurrentId(original.id);

        keyring.reachable = false;
        final failedWrites = <String>{};
        final store = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: _FaultyFiles(
              FileKeyValueStore(dir),
              failWrite: failedWrites,
              writeFailure: StateError('unexpected write bug'),
            ),
          ),
        );
        final container = ProviderContainer(
          overrides: [accountStoreProvider.overrideWithValue(store)],
        );
        addTearDown(container.dispose);

        expect(await container.read(accountsProvider.future), isEmpty);
        await container.read(accountsProvider.notifier).upsert(expired);
        await container.read(currentAccountProvider.notifier).select(expired);
        failedWrites.add('accounts');

        await expectLater(
          container
              .read(currentAccountProvider.notifier)
              .expireIfCurrent(expired),
          throwsA(isA<StateError>()),
        );

        expect(container.read(currentAccountProvider), isNull);
        expect(container.read(authExpiredProvider), same(expired));
        expect(
          container.read(keyringFallbackNoticeProvider),
          isNot(contains(KeyringFallbackNotice.expiredAccountPruningFailed)),
        );
      },
    );

    test(
      'a failed account merge retains unmarked keyring removal state',
      () async {
        final accountA = _userAccount('a', 'a-token');
        final accountC = _userAccount('c', 'c-token');
        final keyring = _FakeKeyring()
          ..data['accounts'] = jsonEncode([accountA.toJson()])
          ..data['accountRemovalFailures'] = jsonEncode([accountA.id])
          ..unwritableKeys.add('accounts.premerge');
        final innerFiles = FileKeyValueStore(dir);
        await innerFiles.write(_flagFile, 'true');
        await innerFiles.write('accounts', jsonEncode([accountC.toJson()]));
        await innerFiles.write(_markerKey('accounts'), 'merge');
        await innerFiles.write('accountRemovalFailures', jsonEncode([]));
        // The first read is `_stageLegacyValues`; fail the reconcile read.
        final files = _FailNthFileRead(
          innerFiles,
          'accountRemovalFailures',
          2,
        );
        final lifecycle = AccountCacheLifecycle();
        final store = AccountStore(
          LinuxKeyringStore(keyring: keyring, files: files),
        );
        final container = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(store),
            cacheLifecycleProvider.overrideWithValue(lifecycle),
            envelopeCacheProvider.overrideWithValue(_NoopEnvelopeCache()),
            imageCacheProvider.overrideWithValue(_NoopImageCache()),
          ],
        );
        addTearDown(container.dispose);

        expect(
          (await container.read(accountsProvider.future)).map((a) => a.id),
          [accountC.id],
        );
        expect(await store.loadRemovalFailures(), {accountA.id});
        expect(lifecycle.isUsable(accountA.id), isFalse);

        await container.read(accountsProvider.notifier).remove(accountC.id);
        keyring.unwritableKeys.remove('accounts.premerge');

        final recoveredLifecycle = AccountCacheLifecycle();
        final recovered = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(_launch(keyring, dir)),
            cacheLifecycleProvider.overrideWithValue(recoveredLifecycle),
          ],
        );
        addTearDown(recovered.dispose);

        expect(
          (await recovered.read(accountsProvider.future)).map((a) => a.id),
          [accountA.id],
        );
        expect(
          await recovered.read(accountStoreProvider).loadRemovalFailures(),
          {accountA.id},
        );
        expect(recoveredLifecycle.isUsable(accountA.id), isFalse);
      },
    );

    test(
      'a failed staged removal cleanup keeps a replacement account signed in',
      () async {
        final accountA = _userAccount('a', 'a-token');
        final accountB = _userAccount('b', 'b-token');
        final keyring = _FakeKeyring()
          ..data['accounts'] = jsonEncode([accountB.toJson()])
          ..data['accountRemovalFailures'] = jsonEncode([])
          ..data['accountRemovalFailures.premerge'] = jsonEncode([])
          ..unwritableKeys.add('accounts');
        final innerFiles = FileKeyValueStore(dir);
        await innerFiles.write(_flagFile, 'true');
        await innerFiles.write('accounts', jsonEncode([accountA.toJson()]));
        await innerFiles.write(_markerKey('accounts'), 'replace');
        await innerFiles.write('currentAccountId', accountA.id);
        await innerFiles.write(_markerKey('currentAccountId'), 'replace');
        await innerFiles.write('accountRemovalFailures', jsonEncode([]));
        await innerFiles.write(_markerKey('accountRemovalFailures'), 'merge');
        await innerFiles.write(
          'staged.accountRemovalFailures',
          'accountRemovalFailures',
        );
        final files = _FaultyFiles(
          innerFiles,
          failDelete: {'staged.accountRemovalFailures'},
        );
        final container = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(
              AccountStore(LinuxKeyringStore(keyring: keyring, files: files)),
            ),
          ],
        );
        addTearDown(container.dispose);

        await container.read(currentAccountProvider.notifier).restore();

        expect(
          await innerFiles.read(_markerKey('accountRemovalFailures')),
          isNull,
        );
        expect(
          await innerFiles.read('staged.accountRemovalFailures'),
          'accountRemovalFailures',
        );
        expect(
          (await container.read(accountsProvider.future)).map((a) => a.id),
          [accountA.id],
        );
        expect(container.read(currentAccountProvider)?.id, accountA.id);
      },
    );

    test(
      'a replace fallback reuses the verified staged removal union',
      () async {
        final accountA = _userAccount('a', 'a-token');
        final accountB = _userAccount('b', 'b-token');
        final keyring = _FakeKeyring()
          ..data['accounts'] = jsonEncode([
            accountA.toJson(),
            accountB.toJson(),
          ])
          ..data['accountRemovalFailures'] = jsonEncode([accountA.id])
          ..data['accountRemovalFailures.premerge'] = jsonEncode([accountA.id])
          ..data['currentAccountId'] = accountB.id;
        keyring.afterRead = (key) {
          if (key == 'accountRemovalFailures.premerge') {
            keyring.reachable = false;
          }
        };
        final files = FileKeyValueStore(dir);
        await files.write(_flagFile, 'true');
        await files.write(
          'accounts',
          jsonEncode([accountA.toJson(), accountB.toJson()]),
        );
        await files.write(_markerKey('accounts'), 'replace');
        await files.write('currentAccountId', accountB.id);
        await files.write(_markerKey('currentAccountId'), 'replace');
        await files.write('accountRemovalFailures', jsonEncode([]));
        await files.write(_markerKey('accountRemovalFailures'), 'merge');
        await files.write(
          'staged.accountRemovalFailures',
          'accountRemovalFailures',
        );
        final lifecycle = AccountCacheLifecycle();
        final store = AccountStore(
          LinuxKeyringStore(keyring: keyring, files: files),
        );
        final container = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(store),
            cacheLifecycleProvider.overrideWithValue(lifecycle),
            envelopeCacheProvider.overrideWithValue(_NoopEnvelopeCache()),
            imageCacheProvider.overrideWithValue(_NoopImageCache()),
          ],
        );
        addTearDown(container.dispose);

        await container.read(currentAccountProvider.notifier).restore();

        expect(container.read(currentAccountProvider)?.id, accountB.id);
        expect(await store.loadRemovalFailures(), {accountA.id});
        expect(lifecycle.isUsable(accountA.id), isFalse);
        expect(lifecycle.isUsable(accountB.id), isTrue);
      },
    );

    test(
      'a failed unmarked current-ID read keeps its verified keyring value',
      () async {
        final accountA = _userAccount('a', 'a-token');
        final keyring = _FakeKeyring()
          ..data['accounts'] = jsonEncode([accountA.toJson()])
          ..data['currentAccountId'] = accountA.id;
        final innerFiles = FileKeyValueStore(dir);
        await innerFiles.write(_flagFile, 'true');
        await innerFiles.write(
          'currentAccountId',
          'https://stale.example#stale',
        );
        // The first read is `_stageLegacyValues`; fail the reconcile read.
        final files = _FailNthFileRead(innerFiles, 'currentAccountId', 2);
        final container = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(
              AccountStore(LinuxKeyringStore(keyring: keyring, files: files)),
            ),
          ],
        );
        addTearDown(container.dispose);

        await container.read(currentAccountProvider.notifier).restore();

        expect(container.read(currentAccountProvider)?.id, accountA.id);
      },
    );

    test(
      'restore retains verified removal state when its merge snapshot write fails',
      () async {
        final keyring = _FakeKeyring();
        final removed = _userAccount('a', 'a-token');
        final current = _userAccount('c', 'c-token');
        final seed = _launch(keyring, dir);
        await seed.save([removed]);
        await seed.markRemovalFailed(removed.id);

        keyring.reachable = false;
        final outage = _launch(keyring, dir);
        expect(await outage.load(), isEmpty);
        await outage.save([current]);
        await outage.writeCurrentId(current.id);
        final files = FileKeyValueStore(dir);
        await files.write('accountRemovalFailures', jsonEncode([]));
        await files.write(_markerKey('accountRemovalFailures'), 'merge');

        keyring.reachable = true;
        keyring.unwritableKeys.add('accountRemovalFailures.premerge');
        final lifecycle = AccountCacheLifecycle();
        final container = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(_launch(keyring, dir)),
            cacheLifecycleProvider.overrideWithValue(lifecycle),
            envelopeCacheProvider.overrideWithValue(_NoopEnvelopeCache()),
            imageCacheProvider.overrideWithValue(_NoopImageCache()),
          ],
        );
        addTearDown(container.dispose);

        await container.read(currentAccountProvider.notifier).restore();

        expect(container.read(currentAccountProvider)?.id, current.id);
        expect(
          (await container.read(accountsProvider.future)).map((a) => a.id),
          [removed.id, current.id],
        );
        expect(lifecycle.isUsable(removed.id), isFalse);
        expect(lifecycle.isUsable(current.id), isTrue);

        await expectLater(
          container.read(accountsProvider.notifier).remove(removed.id),
          throwsA(isA<CachePurgeException>()),
        );
        expect(
          (await container.read(accountsProvider.future)).map((a) => a.id),
          [removed.id, current.id],
        );
        expect(
          await container.read(accountStoreProvider).loadRemovalFailures(),
          contains(removed.id),
        );
        expect(
          await files.read('accountRemovalFailures'),
          jsonEncode([removed.id]),
        );
        expect(
          await files.read(_markerKey('accountRemovalFailures')),
          'merge',
        );
        expect(
          keyring.data['accountRemovalFailures'],
          jsonEncode([removed.id]),
        );

        keyring.unwritableKeys.clear();
        final recoveredLifecycle = AccountCacheLifecycle();
        final recovered = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(_launch(keyring, dir)),
            cacheLifecycleProvider.overrideWithValue(recoveredLifecycle),
            envelopeCacheProvider.overrideWithValue(_NoopEnvelopeCache()),
            imageCacheProvider.overrideWithValue(_NoopImageCache()),
          ],
        );
        addTearDown(recovered.dispose);

        await recovered.read(currentAccountProvider.notifier).restore();
        expect(recovered.read(currentAccountProvider)?.id, current.id);
        expect(
          (await recovered.read(accountsProvider.future)).map((a) => a.id),
          [removed.id, current.id],
        );
        expect(recoveredLifecycle.isUsable(removed.id), isFalse);
        await recovered
            .read(accountsProvider.notifier)
            .remove(removed.id);
        expect(
          (await recovered.read(accountsProvider.future)).map((a) => a.id),
          [current.id],
        );
        expect(
          await recovered.read(accountStoreProvider).loadRemovalFailures(),
          isEmpty,
        );
        expect(keyring.data.containsKey('accountRemovalFailures'), isFalse);

        final afterRemoval = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(_launch(keyring, dir)),
            cacheLifecycleProvider.overrideWithValue(AccountCacheLifecycle()),
            envelopeCacheProvider.overrideWithValue(_NoopEnvelopeCache()),
            imageCacheProvider.overrideWithValue(_NoopImageCache()),
          ],
        );
        addTearDown(afterRemoval.dispose);
        await afterRemoval
            .read(currentAccountProvider.notifier)
            .restore();
        final signedIn = _userAccount('a', 'fresh-token');
        await afterRemoval.read(accountsProvider.notifier).upsert(signedIn);
        await afterRemoval
            .read(currentAccountProvider.notifier)
            .select(signedIn);
        expect(afterRemoval.read(signInBlockedProvider), isFalse);
        expect(
          afterRemoval.read(currentAccountProvider)?.token,
          'fresh-token',
        );
      },
    );

    test(
      'an unstaged removal merge keeps accounts available when staging fails',
      () async {
        final accountA = _userAccount('a', 'a-token');
        final accountB = _userAccount('b', 'b-token');
        final keyring = _FakeKeyring();
        final seed = _launch(keyring, dir);
        await seed.save([accountA, accountB]);
        await seed.writeCurrentId(accountB.id);
        await seed.markRemovalFailed(accountA.id);

        final files = FileKeyValueStore(dir);
        await files.write('accountRemovalFailures', jsonEncode([]));
        await files.write(_markerKey('accountRemovalFailures'), 'merge');
        keyring.unwritableKeys.add('accountRemovalFailures.premerge');
        final lifecycle = AccountCacheLifecycle();
        final store = AccountStore(
          LinuxKeyringStore(keyring: keyring, files: files),
        );
        final container = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(store),
            cacheLifecycleProvider.overrideWithValue(lifecycle),
          ],
        );
        addTearDown(container.dispose);

        await container.read(currentAccountProvider.notifier).restore();

        expect(container.read(currentAccountProvider)?.id, accountB.id);
        expect(
          (await container.read(accountsProvider.future)).map((a) => a.id),
          [accountA.id, accountB.id],
        );
        expect(lifecycle.isUsable(accountA.id), isFalse);
        expect(lifecycle.isUsable(accountB.id), isTrue);
        expect(await store.loadRemovalFailures(), {accountA.id});
        expect(await files.read(_markerKey('accountRemovalFailures')), 'merge');
      },
    );

    test(
      'a removal marker retry preserves keyring intents when C is removed',
      () async {
        final accountA = _userAccount('a', 'a-token');
        final accountC = _userAccount('c', 'c-token');
        final keyring = _FakeKeyring()
          ..data['accounts'] = jsonEncode([accountA.toJson()])
          ..data['accountRemovalFailures'] = jsonEncode([accountA.id])
          ..unwritableKeys.add('accounts.premerge');
        final innerFiles = FileKeyValueStore(dir);
        await innerFiles.write(_flagFile, 'true');
        await innerFiles.write('accounts', jsonEncode([accountC.toJson()]));
        await innerFiles.write(_markerKey('accounts'), 'merge');
        await innerFiles.write('accountRemovalFailures', jsonEncode([]));
        // The first two reads are leftover cleanup and legacy staging; fail
        // the reconciliation read, then let a fallback read confirm absence.
        final files = _FailNthFileRead(
          innerFiles,
          _markerKey('accountRemovalFailures'),
          3,
        );
        final lifecycle = AccountCacheLifecycle();
        final store = AccountStore(
          LinuxKeyringStore(keyring: keyring, files: files),
        );
        final container = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(store),
            cacheLifecycleProvider.overrideWithValue(lifecycle),
            envelopeCacheProvider.overrideWithValue(_NoopEnvelopeCache()),
            imageCacheProvider.overrideWithValue(_NoopImageCache()),
          ],
        );
        addTearDown(container.dispose);

        expect(
          (await container.read(accountsProvider.future)).map((a) => a.id),
          [accountC.id],
        );
        await container.read(accountsProvider.notifier).remove(accountC.id);
        keyring.unwritableKeys.remove('accounts.premerge');

        final recoveredLifecycle = AccountCacheLifecycle();
        final recovered = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(_launch(keyring, dir)),
            cacheLifecycleProvider.overrideWithValue(recoveredLifecycle),
          ],
        );
        addTearDown(recovered.dispose);

        expect(
          (await recovered.read(accountsProvider.future)).map((a) => a.id),
          [accountA.id],
        );
        expect(
          await recovered.read(accountStoreProvider).loadRemovalFailures(),
          {accountA.id},
        );
        expect(recoveredLifecycle.isUsable(accountA.id), isFalse);
      },
    );

    test(
      'a legacy account missing a required field still allows sign-in',
      () async {
        final files = FileKeyValueStore(dir);
        const accountId = 'https://keyring.example#legacy';
        final unreadableAccounts = jsonEncode([
          {
            'serverUrl': 'https://keyring.example',
            'token': 'legacy-token',
            'userId': 'legacy',
          },
        ]);
        await files.write('accounts', unreadableAccounts);
        await files.write(_markerKey('accounts'), 'replace');
        await files.write('currentAccountId', accountId);
        await files.write(_markerKey('currentAccountId'), 'replace');

        final keyring = _FakeKeyring();
        late ProviderContainer container;
        final store = AccountStore(
          LinuxKeyringStore(
            keyring: keyring,
            files: FileKeyValueStore(dir),
            onFallback: (notice) => container
                .read(keyringFallbackNoticeProvider.notifier)
                .report(notice),
          ),
        );
        container = ProviderContainer(
          overrides: [accountStoreProvider.overrideWithValue(store)],
        );
        addTearDown(container.dispose);

        await container.read(currentAccountProvider.notifier).restore();
        expect(container.read(currentAccountProvider), isNull);

        final signedIn = _userAccount('c', 'c-token');
        await container.read(accountsProvider.notifier).upsert(signedIn);
        expect(_tokens(await container.read(accountsProvider.future)), [
          'c-token',
        ]);
        expect(
          container.read(keyringFallbackNoticeProvider),
          contains(KeyringFallbackNotice.corruptProfileData),
        );
        expect(keyring.data['accounts.corruptRecovery'], unreadableAccounts);
        expect(
          container.read(keyringFallbackNoticeProvider),
          isNot(contains(KeyringFallbackNotice.expiredAccountPruningFailed)),
        );
      },
    );

    test(
      'migration outage signs in and keeps the current ID retry marker',
      () async {
        final files = FileKeyValueStore(dir);
        final account = _userAccount('a', 'a-token');
        await AccountStore(files).save([account]);
        await files.write('currentAccountId', account.id);

        final keyring = _FakeKeyring();
        keyring.afterRead = (key) {
          if (key == 'accounts' && keyring.touched.contains('write accounts')) {
            keyring.reachable = false;
          }
        };
        final container = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(_launch(keyring, dir)),
          ],
        );
        addTearDown(container.dispose);

        await container.read(currentAccountProvider.notifier).restore();

        expect(_fileExists(dir, 'accounts'), isFalse);
        expect(_fileExists(dir, 'currentAccountId'), isTrue);
        expect(await files.read('currentAccountId'), account.id);
        expect(await files.read(_markerKey('currentAccountId')), 'replace');
        expect(container.read(currentAccountProvider)?.id, account.id);

        keyring.reachable = true;
        keyring.afterRead = null;
        final recovered = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(_launch(keyring, dir)),
          ],
        );
        addTearDown(recovered.dispose);
        await recovered.read(currentAccountProvider.notifier).restore();
        expect(recovered.read(currentAccountProvider)?.id, account.id);
        expect(await files.read(_markerKey('currentAccountId')), isNull);
      },
    );

    test('a failed restore logs its verification failure kind', () async {
      final logged = _captureDebugPrint();
      await AccountStore(FileKeyValueStore(dir)).save([_account('file-token')]);

      expect(
        _tokens(await _launch(_FakeKeyring(corruptWrites: true), dir).load()),
        ['file-token'],
      );

      expect(
        logged.join('\n'),
        contains(
          'LinuxKeyringStore restore did not verify for accounts: read-back-mismatch',
        ),
      );
    });

    test('a file error from a keyring is rethrown', () async {
      final logged = _captureDebugPrint();

      await expectLater(
        AccountStore(
          LinuxKeyringStore(
            keyring: _ErrnoKeyring(),
            files: FileKeyValueStore(dir),
          ),
        ).load(),
        throwsA(isA<FileSystemException>()),
      );

      expect(logged, isEmpty);
    });

    test('a keyring PlatformException is logged by its code only', () async {
      final logged = _captureDebugPrint();

      await AccountStore(
        LinuxKeyringStore(
          keyring: _PlatformErrorKeyring(),
          files: FileKeyValueStore(dir),
        ),
      ).load();

      final output = logged.join('\n');
      expect(output, contains('PlatformException(no-bus)'));
      expect(output, isNot(contains('raw-secret-message')));
    });
  });
}

/// Captures what the code under test prints through [debugPrint] until the test
/// ends.
List<String> _captureDebugPrint() {
  final logged = <String>[];
  final previous = debugPrint;
  debugPrint = (message, {wrapWidth}) => logged.add(message ?? '');
  addTearDown(() => debugPrint = previous);
  return logged;
}

/// A keyring whose every call fails with a file error that carries EACCES, as a
/// keyring backed by an unreadable file does.
class _ErrnoKeyring extends SecureKeyValueStore {
  @override
  Future<String?> read(String key) async => throw FileSystemException(
    'denied',
    key,
    const OSError('Permission denied', 13),
  );

  @override
  Future<void> write(String key, String value) async =>
      throw FileSystemException(
        'denied',
        key,
        const OSError('Permission denied', 13),
      );

  @override
  Future<void> delete(String key) async => throw FileSystemException(
    'denied',
    key,
    const OSError('Permission denied', 13),
  );
}

/// A keyring whose every call fails with a PlatformException, as the Secret
/// Service plugin does when no bus answers. Its message quotes a value, which
/// must never be logged.
class _PlatformErrorKeyring extends SecureKeyValueStore {
  @override
  Future<String?> read(String key) async => throw PlatformException(
    code: 'no-bus',
    message: 'raw-secret-message',
  );

  @override
  Future<void> write(String key, String value) async => throw PlatformException(
    code: 'no-bus',
    message: 'raw-secret-message',
  );

  @override
  Future<void> delete(String key) async => throw PlatformException(
    code: 'no-bus',
    message: 'raw-secret-message',
  );
}

/// A keyring whose plugin fails with an error rather than an exception, as a
/// platform channel with no binding does.
class _ErrorKeyring extends SecureKeyValueStore {
  const _ErrorKeyring();

  @override
  Future<String?> read(String key) async => throw StateError('no binding');

  @override
  Future<void> write(String key, String value) async =>
      throw StateError('no binding');

  @override
  Future<void> delete(String key) async => throw StateError('no binding');
}

class _MissingPluginKeyring extends SecureKeyValueStore {
  const _MissingPluginKeyring();

  @override
  Future<String?> read(String key) async => throw MissingPluginException();

  @override
  Future<void> write(String key, String value) async =>
      throw MissingPluginException();

  @override
  Future<void> delete(String key) async => throw MissingPluginException();
}

class _UnexpectedErrorKeyring extends SecureKeyValueStore {
  bool failReads = false;
  bool failWrites = false;
  bool failDeletes = false;
  final data = <String, String>{};

  @override
  Future<String?> read(String key) async {
    if (failReads) throw StateError('unexpected keyring read error');
    return data[key];
  }

  @override
  Future<void> write(String key, String value) async {
    if (failWrites) throw StateError('unexpected keyring write error');
    data[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    if (failDeletes) throw StateError('unexpected keyring delete error');
    data.remove(key);
  }
}
