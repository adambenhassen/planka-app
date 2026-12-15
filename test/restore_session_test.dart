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

  test('other restore errors are logged and returned redacted', () async {
    final logged = <String>[];
    final previous = debugPrint;
    debugPrint = (message, {wrapWidth}) => logged.add(message ?? '');
    addTearDown(() => debugPrint = previous);

    final error = await restoreSession(
      () async => throw StateError('token raw-token-text'),
    );

    expect(error, 'Bad state: [REDACTED]');
    final output = logged.join('\n');
    expect(output, contains('StateError'));
    expect(output, contains('.dart'));
    expect(output, contains('[REDACTED]'));
    expect(output, isNot(contains('raw-token-text')));
  });
}
