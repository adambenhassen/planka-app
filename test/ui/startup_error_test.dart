import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:planka_app/auth/profile_lock.dart';
import 'package:planka_app/l10n/gen/app_localizations.dart';
import 'package:planka_app/ui/error_handling.dart';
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

    expect(
      find.text(
        'Planka is already open for this profile. Close the other Planka window, then start Planka again.',
      ),
      findsOneWidget,
    );
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('a restore failure shows localized guidance without details', (
    tester,
  ) async {
    await tester.pumpWidget(
      const StartupErrorApp(error: StartupRestoreFailure()),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    final l10n = AppLocalizations.of(tester.element(find.byType(Scaffold)));
    expect(find.text(l10n.errorStartupRestore), findsOneWidget);
    expect(find.textContaining('Bad state:'), findsNothing);
    expect(find.textContaining('/home/'), findsNothing);
  });
}
