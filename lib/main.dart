import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import 'auth/auth_providers.dart';
import 'auth/profile_lock.dart';
import 'l10n/gen/app_localizations.dart';
import 'router.dart';
import 'security_redaction.dart';
import 'ui/error_handling.dart';
import 'ui/keyring_fallback_banner.dart';
import 'ui/startup_error_app.dart';
import 'ui/theme/app_theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final container = ProviderContainer();
  // Rehydrate the persisted session before the first frame so a returning user
  // lands on their boards instead of the login screen.
  final startupError = await restoreSession(
    () => container.read(currentAccountProvider.notifier).restore(),
  );
  if (startupError != null) {
    // No account opens. The error is shown through the app's error path.
    runApp(StartupErrorApp(error: startupError));
    return;
  }
  runApp(UncontrolledProviderScope(
    container: container,
    child: const PlankaApp(),
  ));
}

/// Runs [restore] and returns the error that keeps the app on the startup error
/// screen, or null when the session is restored. Only [AppAlreadyOpenException]
/// is returned directly: another instance holds this profile. Any other
/// failure is logged with a redacted error and stack, then returned as a safe
/// generic startup error so filesystem paths and exception details stay in the
/// log.
Future<Object?> restoreSession(Future<void> Function() restore) async {
  try {
    await restore();
    return null;
  } on AppAlreadyOpenException catch (error) {
    return error;
  } on Object catch (error, stack) {
    final path = error is FileSystemException ? error.path : null;
    final file = path == null || path.isEmpty ? 'unknown' : p.basename(path);
    final message = error is FileSystemException
        ? 'FileSystemException(errno: ${error.osError?.errorCode ?? 'unknown'}, '
              'file: $file)'
        : redactDiagnostic(error);
    debugPrint(
      'Session restore failed (${error.runtimeType}): $message\n'
      '${redactDiagnostic(stack)}',
    );
    return const StartupRestoreFailure();
  }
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
      builder: (context, child) =>
          KeyringFallbackBanner(child: child ?? const SizedBox.shrink()),
    );
  }
}
