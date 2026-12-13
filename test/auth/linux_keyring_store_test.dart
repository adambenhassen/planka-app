import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:planka_app/auth/accounts.dart';

/// In-memory stand-in for the Secret Service. [reachable] false makes every
/// call fail, as it does with no keyring running. [corruptWrites] stores a
/// different value than the one written, so a read-back differs.
class _FakeKeyring implements SecureKeyValueStore {
  _FakeKeyring({this.reachable = true, this.corruptWrites = false});

  bool reachable;
  bool corruptWrites;
  int writesToFail = 0;
  final Map<String, String> data = {};

  void _check() {
    if (!reachable) throw StateError('no Secret Service');
  }

  @override
  Future<String?> read(String key) async {
    _check();
    return data[key];
  }

  @override
  Future<void> write(String key, String value) async {
    _check();
    if (writesToFail > 0) {
      writesToFail--;
      throw StateError('keyring write failed');
    }
    data[key] = corruptWrites ? '$value-corrupt' : value;
  }

  @override
  Future<void> delete(String key) async {
    _check();
    data.remove(key);
  }
}

Account _account(String token) => Account(
  serverUrl: 'https://keyring.example',
  token: token,
  userId: 'u1',
  displayName: 'Keyring',
);

/// One app launch: a fresh store over the shared keyring and profile directory.
AccountStore _launch(_FakeKeyring keyring, Directory dir) => AccountStore(
  LinuxKeyringStore(keyring: keyring, files: FileKeyValueStore(dir)),
);

List<String> _tokens(List<Account> accounts) =>
    accounts.map((a) => a.token).toList();

bool _fileExists(Directory dir, String key) =>
    File('${dir.path}/$key').existsSync();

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
        expect(
          dir.existsSync() ? dir.listSync() : <FileSystemEntity>[],
          isEmpty,
        );
        expect(_tokens(await store.load()), ['keyring-token']);
        expect(await store.readCurrentId(), 'https://keyring.example#u1');
        expect(await store.loadRemovalFailures(), {'https://gone.example#u2'});

        await store.clearRemovalFailed('https://gone.example#u2');
        expect(await store.loadRemovalFailures(), isEmpty);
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

        final repaired = _FakeKeyring()..data.addAll(corrupt.data);
        final nextLaunch = _launch(repaired, dir);

        expect(_tokens(await nextLaunch.load()), ['file-token']);
        expect(_fileExists(dir, 'accounts'), isFalse);
        expect(repaired.data['accounts'], contains('file-token'));
      },
    );

    test('keeps the file and the account when a keyring write fails during the move', () async {
      await AccountStore(FileKeyValueStore(dir)).save([_account('file-token')]);
      final keyring = _FakeKeyring()..writesToFail = 1;

      final store = _launch(keyring, dir);

      expect(_tokens(await store.load()), ['file-token']);
      expect(_fileExists(dir, 'accounts'), isTrue);
    });

    test(
      'a keyring value is used and never overwritten by a file value',
      () async {
        await AccountStore(FileKeyValueStore(dir))
            .save([_account('file-token')]);
        final keyring = _FakeKeyring()
          ..data['accounts'] = jsonEncode([_account('keyring-token').toJson()]);

        final store = _launch(keyring, dir);

        expect(_tokens(await store.load()), ['keyring-token']);
        expect(_fileExists(dir, 'accounts'), isTrue);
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

    test('with no home directory it still uses a reachable keyring', () async {
      final keyring = _FakeKeyring();
      final store = AccountStore(
        LinuxKeyringStore(keyring: keyring, files: const NoHomeKeyValueStore()),
      );

      await store.save([_account('no-home-token')]);

      expect(keyring.data['accounts'], contains('no-home-token'));
      expect(_tokens(await store.load()), ['no-home-token']);
    });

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
  });
}
