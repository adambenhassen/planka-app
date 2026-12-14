import 'package:flutter/material.dart';

import '../l10n/gen/app_localizations.dart';
import 'error_handling.dart';
import 'theme/app_theme.dart';

/// The app's entry when another instance already holds this Linux profile. It
/// opens no account and shows the same error the app shows for other storage
/// failures.
class AlreadyOpenApp extends StatelessWidget {
  const AlreadyOpenApp({super.key, required this.error});

  final Object error;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      theme: AppTheme.light,
      home: _AlreadyOpenHome(error: error),
    );
  }
}

class _AlreadyOpenHome extends StatefulWidget {
  const _AlreadyOpenHome({required this.error});

  final Object error;

  @override
  State<_AlreadyOpenHome> createState() => _AlreadyOpenHomeState();
}

class _AlreadyOpenHomeState extends State<_AlreadyOpenHome> {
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
