import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:planka_app/auth/accounts.dart';
import 'package:planka_app/auth/auth_providers.dart';

Account _account() => Account(
  serverUrl: 'https://planka.example',
  token: 'wiring-token',
  userId: 'u1',
  displayName: 'Wiring',
);

/// A keyring that no Secret Service answers, as on a machine with none running.
/// Every call fails, so the test never reaches a real keyring.
class _UnreachableKeyring implements SecureKeyValueStore {
  @override
  Future<String?> read(String key) async =>
      throw PlatformException(code: 'keyring-unavailable');

  @override
  Future<void> write(String key, String value) async =>
      throw PlatformException(code: 'keyring-unavailable');

  @override
  Future<void> delete(String key) async =>
      throw PlatformException(code: 'keyring-unavailable');
}

/// Records each keyring call and stores values in memory.
class _RecordingKeyring implements SecureKeyValueStore {
  final List<String> calls = [];
  final Map<String, String> data = {};

  @override
  Future<String?> read(String key) async {
    calls.add('read $key');
    return data[key];
  }

  @override
  Future<void> write(String key, String value) async {
    calls.add('write $key');
    data[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    calls.add('delete $key');
    data.remove(key);
  }
}

/// A profile lock that another instance holds.
class _HeldLock implements ProfileLock {
  @override
  Future<bool> acquire() async => false;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'with HOME set, Linux falls back to files when the keyring is unreachable',
    () async {
      final home = await Directory.systemTemp.createTemp('planka_wiring_home');
      addTearDown(() => home.deleteSync(recursive: true));

      final environment = {'HOME': home.path};
      final keyring = _UnreachableKeyring();
      expect(
        linuxKeyValueStoreFor(environment, keyring: keyring),
        isA<ProfileLockedStore>(),
      );

      // The keyring is unreachable, so the save lands in the home file store.
      final store = AccountStore(
        linuxKeyValueStoreFor(environment, keyring: keyring),
      );
      await store.save([_account()]);
      expect(File('${home.path}/.planka_app/accounts').existsSync(), isTrue);
      expect((await store.load()).map((a) => a.token), ['wiring-token']);
    },
  );

  test('with HOME set, Linux stores accounts in a reachable keyring', () async {
    final home = await Directory.systemTemp.createTemp('planka_wiring_home');
    addTearDown(() => home.deleteSync(recursive: true));

    final keyring = _RecordingKeyring();
    final store = AccountStore(
      linuxKeyValueStoreFor({'HOME': home.path}, keyring: keyring),
    );

    await store.save([_account()]);

    expect(keyring.data['accounts'], contains('wiring-token'));
    expect(File('${home.path}/.planka_app/accounts').existsSync(), isFalse);
  });

  test(
    'the provider platform selector keeps the Linux keyring branch',
    () async {
      final home = await Directory.systemTemp.createTemp('planka_wiring_home');
      addTearDown(() => home.deleteSync(recursive: true));
      final keyring = _RecordingKeyring();
      final storage = accountKeyValueStoreForPlatform(
        isMobile: false,
        isLinux: true,
        environment: {'HOME': home.path},
        keyring: keyring,
      );

      await AccountStore(storage).save([_account()]);

      expect(storage, isA<ProfileLockedStore>());
      expect(keyring.data['accounts'], contains('wiring-token'));
    },
  );

  test('the provider platform selector uses file storage for macOS', () {
    final storage = accountKeyValueStoreForPlatform(
      isMobile: false,
      isLinux: false,
      environment: {'HOME': '/tmp/planka-macos'},
    );

    expect(storage, isA<FileKeyValueStore>());
  });

  test('the provider platform selector uses file storage for Windows', () {
    final storage = accountKeyValueStoreForPlatform(
      isMobile: false,
      isLinux: false,
      environment: {'USERPROFILE': r'C:\Users\planka'},
    );

    expect(storage, isA<FileKeyValueStore>());
  });

  test('the provider platform selector uses secure storage for Android', () {
    final storage = accountKeyValueStoreForPlatform(
      isMobile: true,
      isLinux: false,
      environment: const {},
    );

    expect(storage, isA<FlutterSecureKeyValueStore>());
  });

  test('the provider platform selector uses secure storage for iOS', () {
    final storage = accountKeyValueStoreForPlatform(
      isMobile: true,
      isLinux: false,
      environment: const {},
    );

    expect(storage, isA<FlutterSecureKeyValueStore>());
  });

  test(
    'with no HOME, Linux uses the no-home store and refuses to save',
    () async {
      expect(linuxKeyValueStoreFor({}), isA<NoHomeKeyValueStore>());

      final store = AccountStore(linuxKeyValueStoreFor({}));
      await expectLater(
        store.save([_account()]),
        throwsA(isA<AccountStorageUnavailableException>()),
      );
    },
  );

  test(
    'a profile held by another instance fails restore() before any keyring call',
    () async {
      final home = await Directory.systemTemp.createTemp('planka_held_home');
      addTearDown(() => home.deleteSync(recursive: true));
      final keyring = _RecordingKeyring();
      final container = ProviderContainer(
        overrides: [
          accountStoreProvider.overrideWithValue(
            AccountStore(
              linuxKeyValueStore(
                home: home.path,
                keyring: keyring,
                lock: _HeldLock(),
              ),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);

      await expectLater(
        container.read(currentAccountProvider.notifier).restore(),
        throwsA(isA<AppAlreadyOpenException>()),
      );
      expect(keyring.calls, isEmpty);
    },
  );
}
