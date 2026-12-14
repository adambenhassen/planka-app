import 'package:flutter_test/flutter_test.dart';
import 'package:planka_app/auth/profile_lock.dart';
import 'package:planka_app/ui/already_open_app.dart';

void main() {
  testWidgets('a second instance shows that the profile is already open', (
    tester,
  ) async {
    await tester.pumpWidget(
      const AlreadyOpenApp(error: AppAlreadyOpenException()),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    expect(
      find.text('Planka is already open for this profile.'),
      findsOneWidget,
    );
  });
}
