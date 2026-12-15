import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import 'attachment_copies.dart';
import 'auth/accounts.dart';
import 'auth/auth_providers.dart';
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
  // Copies from earlier runs are removed in the background, so the first frame
  // does not wait for them. prepare waits for this cleanup, so no attachment
  // is downloaded before it finishes.
  unawaited(purgeStaleCopiesAtLaunch(container));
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
  runApp(
    UncontrolledProviderScope(container: container, child: const PlankaApp()),
  );
}

/// Runs [restore] and returns the error that keeps the app on the startup error
/// screen, or null when the session is restored or the user should sign in.
/// Corrupt profile data fails closed and starts the app without a session.
/// [AppAlreadyOpenException] is returned directly because another instance
/// holds this profile. Other failures are logged with a redacted error and
/// stack, then returned as a safe generic startup error.
Future<Object?> restoreSession(Future<void> Function() restore) async {
  try {
    await restore();
    return null;
  } on AppAlreadyOpenException catch (error) {
    return error;
  } on CorruptProfileStateException {
    // No saved account is safe to open. Start normally with no current account
    // so the router takes the user to sign-in for recovery.
    return null;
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
