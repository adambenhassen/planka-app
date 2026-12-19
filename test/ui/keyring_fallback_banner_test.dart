import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:planka_app/auth/accounts.dart';
import 'package:planka_app/auth/auth_providers.dart';
import 'package:planka_app/l10n/gen/app_localizations.dart';
import 'package:planka_app/ui/keyring_fallback_banner.dart';

class _EditCounter extends StatefulWidget {
  const _EditCounter();

  @override
  State<_EditCounter> createState() => _EditCounterState();
}

class _EditCounterState extends State<_EditCounter> {
  var edits = 0;

  @override
  Widget build(BuildContext context) => TextButton(
    onPressed: () => setState(() => edits++),
    child: Text('edits: $edits'),
  );
}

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
          theme: ThemeData(splashFactory: NoSplash.splashFactory),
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

  testWidgets(
    'higher-priority notices show first and retain lower-priority notices',
    (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final notice = container.read(keyringFallbackNoticeProvider.notifier);
      notice.report(KeyringFallbackNotice.expiredAccountPruningFailed);
      notice.report(KeyringFallbackNotice.profileStorageUnavailable);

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
      expect(find.text(l10n.noticeProfileStorageUnavailable), findsOneWidget);

      notice.report(KeyringFallbackNotice.savedAccountsUnavailable);
      await tester.pump();
      expect(find.text(l10n.noticeSavedAccountsUnavailable), findsOneWidget);

      await tester.tap(find.text(l10n.actionClose));
      await tester.pump();
      expect(find.text(l10n.noticeProfileStorageUnavailable), findsOneWidget);

      await tester.tap(find.text(l10n.actionClose));
      await tester.pump();
      expect(find.text(l10n.noticeExpiredAccountPruningFailed), findsOneWidget);
    },
  );

  testWidgets(
    'recoverable corrupt profile data prompts sign-in recovery',
    (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container
          .read(keyringFallbackNoticeProvider.notifier)
          .report(KeyringFallbackNotice.corruptProfileData);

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
      expect(find.text(l10n.noticeCorruptProfileData), findsOneWidget);
      expect(find.textContaining('Sign-in is blocked'), findsNothing);
    },
  );

  testWidgets('blocked sign-in explains the restart recovery step', (
    tester,
  ) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    container
        .read(keyringFallbackNoticeProvider.notifier)
        .report(KeyringFallbackNotice.signInBlocked);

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
    expect(find.text(l10n.noticeSignInBlocked), findsOneWidget);
    expect(find.textContaining('restart Planka'), findsOneWidget);
    expect(find.textContaining('system keyring'), findsOneWidget);
    expect(find.textContaining('profile folder permissions'), findsOneWidget);
    expect(find.textContaining('rollback.<key>'), findsNothing);
  });

  testWidgets(
    'expired account selection failures have a distinct recovery notice',
    (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container
          .read(keyringFallbackNoticeProvider.notifier)
          .report(KeyringFallbackNotice.expiredAccountSelectionFailed);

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
      expect(
        find.text(l10n.noticeExpiredAccountSelectionFailed),
        findsOneWidget,
      );
    },
  );

  testWidgets('profile and saved account failures explain how to recover', (
    tester,
  ) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    container
        .read(keyringFallbackNoticeProvider.notifier)
        .report(KeyringFallbackNotice.profileStorageUnavailable);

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
    expect(find.text(l10n.noticeProfileStorageUnavailable), findsOneWidget);

    container
        .read(keyringFallbackNoticeProvider.notifier)
        .report(KeyringFallbackNotice.savedAccountsUnavailable);
    await tester.pump();
    expect(find.text(l10n.noticeSavedAccountsUnavailable), findsOneWidget);
  });

  testWidgets('child state survives showing and dismissing the banner', (
    tester,
  ) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: ThemeData(splashFactory: NoSplash.splashFactory),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: KeyringFallbackBanner(
            child: const Scaffold(body: _EditCounter()),
          ),
        ),
      ),
    );

    await tester.tap(find.text('edits: 0'));
    await tester.pump();
    expect(find.text('edits: 1'), findsOneWidget);

    container
        .read(keyringFallbackNoticeProvider.notifier)
        .report(KeyringFallbackNotice.usingFileStorage);
    await tester.pump();
    expect(find.text('edits: 1'), findsOneWidget);

    final l10n = AppLocalizations.of(tester.element(find.byType(Scaffold)));
    await tester.tap(find.text(l10n.actionClose));
    await tester.pump();
    expect(find.text('edits: 1'), findsOneWidget);
  });
}
