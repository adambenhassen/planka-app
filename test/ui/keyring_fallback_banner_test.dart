import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:planka_app/auth/accounts.dart';
import 'package:planka_app/auth/auth_providers.dart';
import 'package:planka_app/l10n/gen/app_localizations.dart';
import 'package:planka_app/ui/keyring_fallback_banner.dart';

void main() {
  testWidgets('file-store fallback is shown and can be dismissed', (
    tester,
  ) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    container
        .read(keyringFallbackNoticeProvider.notifier)
        .report(KeyringFallbackNotice.usingFileStorage);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: KeyringFallbackBanner(child: const Scaffold()),
        ),
      ),
    );

    final l10n = AppLocalizations.of(tester.element(find.byType(Scaffold)));
    expect(find.text(l10n.noticeKeyringFileFallback), findsOneWidget);

    await tester.tap(find.text(l10n.actionClose));
    await tester.pump();

    expect(find.text(l10n.noticeKeyringFileFallback), findsNothing);
  });

  testWidgets('cold outage explains why saved accounts are unavailable', (
    tester,
  ) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    container
        .read(keyringFallbackNoticeProvider.notifier)
        .report(KeyringFallbackNotice.savedAccountsUnavailable);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: KeyringFallbackBanner(child: const Scaffold()),
        ),
      ),
    );

    final l10n = AppLocalizations.of(tester.element(find.byType(Scaffold)));
    expect(find.text(l10n.noticeSavedAccountsUnavailable), findsOneWidget);
  });
}
