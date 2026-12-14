import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:planka_app/auth/accounts.dart';
import 'package:planka_app/auth/auth_providers.dart';

Account _account() => Account(
  serverUrl: 'https://planka.example',
  token: 'wiring-token',
  userId: 'u1',
  displayName: 'Wiring',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'with HOME set, Linux uses the keyring over the home file store',
    () async {
      final home = await Directory.systemTemp.createTemp('planka_wiring_home');
      addTearDown(() => home.deleteSync(recursive: true));

      final environment = {'HOME': home.path};
      expect(linuxKeyValueStoreFor(environment), isA<LinuxKeyringStore>());

      // No Secret Service answers in tests, so the save lands in the home file store.
      final store = AccountStore(linuxKeyValueStoreFor(environment));
      await store.save([_account()]);
      expect(File('${home.path}/.planka_app/accounts').existsSync(), isTrue);
      expect((await store.load()).map((a) => a.token), ['wiring-token']);
    },
  );

  test(
    'with no HOME, Linux uses the keyring over the no-home store and refuses to save',
    () async {
      expect(linuxKeyValueStoreFor({}), isA<LinuxKeyringStore>());

      final store = AccountStore(linuxKeyValueStoreFor({}));
      await expectLater(
        store.save([_account()]),
        throwsA(isA<AccountStorageUnavailableException>()),
      );
    },
  );
}
