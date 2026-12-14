import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:planka_app/auth/profile_lock.dart';
import 'package:planka_app/ui/startup_error_app.dart';

void main() {
  testWidgets('a second instance shows that the profile is already open', (
    tester,
  ) async {
    await tester.pumpWidget(
      const StartupErrorApp(error: AppAlreadyOpenException()),
    );
    await tester.pump();
    // A SnackBar dismisses after about 4 seconds, so the text must outlast it.
    await tester.pump(const Duration(seconds: 5));

    expect(find.text('Planka is already open for this profile.'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('any other startup error is shown through the same path', (
    tester,
  ) async {
    await tester.pumpWidget(StartupErrorApp(error: StateError('marker is bad')));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    expect(find.textContaining('marker is bad'), findsOneWidget);
  });
}
