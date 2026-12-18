import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'api/planka_api.dart';
import 'attachment_copies.dart';
import 'auth/auth_providers.dart';
import 'cache_permissions.dart';
import 'l10n/gen/app_localizations.dart';
import 'router.dart';
import 'ui/theme/app_theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Restrict caches left by earlier desktop builds even when no account is
  // restored. A later cache read awaits its own preparation before using data.
  unawaited(prepareDesktopCachePermissionsAtLaunch());
  // Image caches that earlier Linux builds left under /tmp. Not awaited so a
  // slow delete never holds the first frame; the purge logs its own failures
  // and never throws.
  unawaited(purgeLegacyLinuxImageCache());
  final container = ProviderContainer();
  // Copies from earlier runs are removed in the background, so the first frame
  // does not wait for them. prepare waits for this cleanup, so no attachment
  // is downloaded before it finishes.
  unawaited(purgeStaleCopiesAtLaunch(container));
  // Rehydrate the persisted session before the first frame so a returning user
  // lands on their boards instead of the login screen.
  await container.read(currentAccountProvider.notifier).restore();
  runApp(
    UncontrolledProviderScope(container: container, child: const PlankaApp()),
  );
}

class PlankaApp extends ConsumerWidget {
  const PlankaApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return MaterialApp.router(
      // Follows the system locale; English is the only complete locale, so
      // Flutter's default resolution falls back to it for anything else.
      onGenerateTitle: (context) => AppLocalizations.of(context).appTitle,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      theme: AppTheme.light,
      routerConfig: ref.watch(routerProvider),
    );
  }
}
