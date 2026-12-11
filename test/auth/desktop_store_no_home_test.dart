import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:planka_app/api/envelope.dart';
import 'package:planka_app/api/planka_api.dart';
import 'package:planka_app/auth/accounts.dart';
import 'package:planka_app/auth/auth_providers.dart';

class _ProfileApi extends PlankaApi {
  _ProfileApi(super.serverUrl, super.token);

  @override
  Future<Envelope> get(String path, {Map<String, dynamic>? query}) async =>
      Envelope.parse({
        'item': {'id': 'u1', 'name': 'No Home', 'role': 'boardUser'}
      });
}

/// Runs [body] with the system temp directory redirected to a fresh fixture
/// that this test owns. The legacy fallback (`<temp>/.planka_app`) then resolves
/// inside that fixture, so the shared temp directory is never read or deleted.
Future<void> _withPrivateSystemTemp(
  Future<void> Function(Directory tempRoot) body,
) async {
  final tempRoot = await Directory.systemTemp.createTemp('planka_no_home');
  addTearDown(() {
    if (tempRoot.existsSync()) tempRoot.deleteSync(recursive: true);
  });
  await IOOverrides.runZoned(
    () => body(tempRoot),
    getSystemTempDirectory: () => tempRoot,
  );
}

void main() {
  group('desktop account store without a home directory', () {
    for (final environment in <String, Map<String, String>>{
      'unset': {},
      'empty': {'HOME': '', 'USERPROFILE': ''},
    }.entries) {
      test('${environment.key} HOME and USERPROFILE write nothing', () {
        return _withPrivateSystemTemp((tempRoot) async {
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

          expect(tempRoot.listSync(), isEmpty);
        });
      });

      test('${environment.key} HOME and USERPROFILE read no planted accounts',
          () {
        return _withPrivateSystemTemp((tempRoot) async {
          final planted = Directory('${tempRoot.path}/.planka_app')
            ..createSync();
          File('${planted.path}/accounts').writeAsStringSync(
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
      });
    }

    test('sign-in adds no account and keeps no session', () {
      return _withPrivateSystemTemp((tempRoot) async {
        final container = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(
              AccountStore(desktopKeyValueStoreFor(const {})),
            ),
          ],
        );
        addTearDown(container.dispose);

        await container.read(accountsProvider.future);
        final api = _ProfileApi('https://no-home.example', 'no-home-token');

        await expectLater(
          container
              .read(currentAccountProvider.notifier)
              .signIn(api, 'https://no-home.example'),
          throwsA(isA<AccountStorageUnavailableException>()),
        );

        expect(tempRoot.listSync(), isEmpty);
        expect(container.read(accountsProvider).value, isEmpty);
        expect(container.read(currentAccountProvider), isNull);
      });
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
