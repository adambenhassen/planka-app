import 'package:flutter/material.dart';

import '../l10n/gen/app_localizations.dart';
import 'error_handling.dart';
import 'theme/app_theme.dart';

/// The app's entry when startup cannot restore the session, such as a profile
/// held by another instance. It opens no account and shows the error in its
/// body, where it stays on screen.
class StartupErrorApp extends StatelessWidget {
  const StartupErrorApp({super.key, required this.error});

  final Object error;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      theme: AppTheme.light,
      home: _StartupErrorHome(error: error),
    );
  }
}

class _StartupErrorHome extends StatelessWidget {
  const _StartupErrorHome({required this.error});

  final Object error;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            apiErrorMessage(context, error),
            textAlign: TextAlign.center,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        ),
      ),
    );
  }
}
