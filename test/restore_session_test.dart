import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:planka_app/auth/profile_lock.dart';
import 'package:planka_app/main.dart';

void main() {
  test('a successful restore starts the app with no startup error', () async {
    expect(await restoreSession(() async {}), isNull);
  });

  test('a profile held by another instance is a startup error', () async {
    final error = await restoreSession(
      () async => throw const AppAlreadyOpenException(),
    );

    expect(error, isA<AppAlreadyOpenException>());
  });

  test(
    'any other restore error is logged with its type and stack, then rethrown',
    () async {
      final logged = <String>[];
      final previous = debugPrint;
      debugPrint = (message, {wrapWidth}) => logged.add(message ?? '');
      addTearDown(() => debugPrint = previous);
      final failure = StateError('raw-token-text');

      await expectLater(
        restoreSession(() async => throw failure),
        throwsA(same(failure)),
      );

      final output = logged.join('\n');
      expect(output, contains('StateError'));
      expect(output, contains('.dart'));
      expect(output, isNot(contains('raw-token-text')));
    },
  );
}
