import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:planka_app/auth/accounts.dart';
import 'package:planka_app/auth/auth_providers.dart';

/// The directory the store used before it refused to run without a home.
Directory get _legacyFallbackDir =>
    Directory('${Directory.systemTemp.path}/.planka_app');

void main() {
  group('desktop account store without a home directory', () {
    for (final environment in <String, Map<String, String>>{
      'unset': {},
      'empty': {'HOME': '', 'USERPROFILE': ''},
    }.entries) {
      test('${environment.key} HOME and USERPROFILE write nothing', () async {
        final fallback = _legacyFallbackDir;
        if (fallback.existsSync()) {
          markTestSkipped('${fallback.path} already exists; not touching it');
          return;
        }
        addTearDown(() {
          if (fallback.existsSync()) fallback.deleteSync(recursive: true);
        });
        final store = AccountStore(
          desktopKeyValueStoreFor(environment.value),
        );
        final account = Account(
          serverUrl: 'https://no-home.example',
          token: 'no-home-token',
          userId: 'u1',
          displayName: 'No Home',
        );

        await expectLater(
          store.save([account]),
          throwsA(isA<AccountStorageUnavailableException>()),
        );

        expect(fallback.existsSync(), isFalse);
      });

      test('${environment.key} HOME and USERPROFILE read no planted accounts',
          () async {
        final fallback = _legacyFallbackDir;
        if (fallback.existsSync()) {
          markTestSkipped('${fallback.path} already exists; not touching it');
          return;
        }
        addTearDown(() {
          if (fallback.existsSync()) fallback.deleteSync(recursive: true);
        });
        fallback.createSync();
        File('${fallback.path}/accounts').writeAsStringSync(
          '[{"serverUrl":"https://planted.example","token":"planted-token",'
          '"userId":"u1","displayName":"Planted"}]',
        );
        final store = AccountStore(
          desktopKeyValueStoreFor(environment.value),
        );

        expect(await store.load(), isEmpty);
        expect(await store.readCurrentId(), isNull);
        expect(await store.loadRemovalFailures(), isEmpty);
      });
    }

    test('sign-in adds no account and keeps no session', () async {
      final container = ProviderContainer(
        overrides: [
          accountStoreProvider.overrideWithValue(
            AccountStore(desktopKeyValueStoreFor(const {})),
          ),
        ],
      );
      addTearDown(container.dispose);

      await container.read(accountsProvider.future);
      final account = Account(
        serverUrl: 'https://no-home.example',
        token: 'no-home-token',
        userId: 'u1',
        displayName: 'No Home',
      );

      await expectLater(
        container.read(accountsProvider.notifier).upsert(account),
        throwsA(isA<AccountStorageUnavailableException>()),
      );

      expect(container.read(accountsProvider).value, isEmpty);
      expect(container.read(currentAccountProvider), isNull);
    });

    test('a home directory keeps accounts in the owner-only store', () async {
      final home = await Directory.systemTemp.createTemp('planka_home');
      addTearDown(() => home.deleteSync(recursive: true));
      final store = AccountStore(
        desktopKeyValueStoreFor({'HOME': home.path}),
      );
      final account = Account(
        serverUrl: 'https://home.example',
        token: 'home-token',
        userId: 'u1',
        displayName: 'Home',
      );

      await store.save([account]);

      expect(
        File('${home.path}/.planka_app/accounts').existsSync(),
        isTrue,
      );
      expect(
        (await store.load()).map((a) => a.token),
        ['home-token'],
      );
    });

    test('USERPROFILE is used when HOME is unset on Windows', () async {
      final profile = await Directory.systemTemp.createTemp('planka_profile');
      addTearDown(() => profile.deleteSync(recursive: true));
      final store = desktopKeyValueStoreFor({'USERPROFILE': profile.path});

      await store.write('accounts', '[]');

      expect(
        File('${profile.path}/.planka_app/accounts').readAsStringSync(),
        '[]',
      );
    });
  });
}
