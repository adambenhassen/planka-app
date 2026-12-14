import 'package:flutter/material.dart';

import '../l10n/gen/app_localizations.dart';
import 'error_handling.dart';
import 'theme/app_theme.dart';

/// The app's entry when startup cannot restore the session, such as a profile
/// held by another instance. It opens no account and shows the error through
/// the app's error path.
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

class _StartupErrorHome extends StatefulWidget {
  const _StartupErrorHome({required this.error});

  final Object error;

  @override
  State<_StartupErrorHome> createState() => _StartupErrorHomeState();
}

class _StartupErrorHomeState extends State<_StartupErrorHome> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) showApiError(context, widget.error);
    });
  }

  @override
  Widget build(BuildContext context) => const Scaffold();
}
