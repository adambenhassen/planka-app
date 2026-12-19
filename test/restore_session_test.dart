import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:planka_app/auth/accounts.dart';
import 'package:planka_app/auth/auth_providers.dart';
import 'package:planka_app/main.dart';
import 'package:planka_app/ui/error_handling.dart';

void main() {
  testWidgets('the loading frame appears before session restore completes', (
    tester,
  ) async {
    final restoreStarted = Completer<void>();
    final finishRestore = Completer<void>();

    await tester.pumpWidget(
      ProviderScope(
        child: StartupRestoreGate(
          restore: () async {
            restoreStarted.complete();
            await finishRestore.future;
          },
          app: const MaterialApp(home: Scaffold(body: Text('Ready'))),
        ),
      ),
    );

    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    await restoreStarted.future;
    expect(find.text('Ready'), findsNothing);

    finishRestore.complete();
    await tester.pumpAndSettle();
    expect(find.text('Ready'), findsOneWidget);
  });

  testWidgets('startup restore errors replace the loading frame', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        child: StartupRestoreGate(
          restore: () async => throw const AppAlreadyOpenException(),
          app: const MaterialApp(home: Scaffold(body: Text('Ready'))),
        ),
      ),
    );

    await tester.pumpAndSettle();
    expect(
      find.text(
        'Planka is already open for this profile. Close the other Planka window, then start Planka again.',
      ),
      findsOneWidget,
    );
    expect(find.text('Ready'), findsNothing);
  });

  testWidgets('corrupt profile restore blocks sign-in and shows its notice', (
    tester,
  ) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: StartupRestoreGate(
          restore: () async => throw const CorruptProfileStateException(),
          app: const MaterialApp(home: Scaffold(body: Text('Ready'))),
        ),
      ),
    );

    await tester.pumpAndSettle();
    expect(find.text('Ready'), findsOneWidget);
    expect(container.read(signInBlockedProvider), isTrue);
    expect(
      container.read(keyringFallbackNoticeProvider),
      contains(KeyringFallbackNotice.signInBlocked),
    );
  });

  test('a successful restore starts the app with no startup error', () async {
    expect(await restoreSession(() async {}), isNull);
  });

  test('a profile held by another instance is a startup error', () async {
    final error = await restoreSession(
      () async => throw const AppAlreadyOpenException(),
    );

    expect(error, isA<AppAlreadyOpenException>());
  });

  test('corrupt profile data is returned for startup recovery handling', () async {
    final error = await restoreSession(
      () async => throw const CorruptProfileStateException(),
    );

    expect(error, isA<CorruptProfileStateException>());
  });

  test('corrupt profile restore logs only the exception type', () async {
    final logged = <String>[];
    final previous = debugPrint;
    debugPrint = (message, {wrapWidth}) => logged.add(message ?? '');
    addTearDown(() => debugPrint = previous);

    expect(
      await restoreSession(
        () async => throw const CorruptProfileStateException(),
      ),
      isA<CorruptProfileStateException>(),
    );
    expect(
      logged.join('\n'),
      contains('Session restore failed (CorruptProfileStateException)'),
    );
  });

  test('restore errors are logged and hidden from UI', () async {
    final logged = <String>[];
    final previous = debugPrint;
    debugPrint = (message, {wrapWidth}) => logged.add(message ?? '');
    addTearDown(() => debugPrint = previous);

    final error = await restoreSession(
      () async => throw StateError('token raw-token-text'),
    );

    expect(error, isA<StartupRestoreFailure>());
    final output = logged.join('\n');
    expect(output, contains('StateError'));
    expect(output, contains('.dart'));
    expect(output, contains('[REDACTED]'));
    expect(output, isNot(contains('raw-token-text')));
  });

  test(
    'filesystem errors log the errno and filename without the full path',
    () async {
      const path = '/home/sam/.planka_app/.lock';
      final logged = <String>[];
      final previous = debugPrint;
      debugPrint = (message, {wrapWidth}) => logged.add(message ?? '');
      addTearDown(() => debugPrint = previous);

      final error = await restoreSession(
        () async => throw const FileSystemException(
          'denied',
          path,
          OSError('denied', 13),
        ),
      );

      expect(error, isA<StartupRestoreFailure>());
      final output = logged.join('\n');
      expect(output, contains('13'));
      expect(output, contains('.lock'));
      expect(output, isNot(contains(path)));
    },
  );
}
