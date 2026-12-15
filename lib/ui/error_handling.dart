import 'package:flutter/material.dart';

import '../api/planka_api.dart';
import '../auth/accounts.dart';
import '../l10n/gen/app_localizations.dart';
import '../security_redaction.dart';

/// Safe startup state used in place of exposing an internal restore error.
class StartupRestoreFailure implements Exception {
  const StartupRestoreFailure();
}

/// The user-facing text for [error].
String apiErrorMessage(BuildContext context, Object error) => switch (error) {
  ApiException(statusCode: 401) =>
    AppLocalizations.of(context).errorInvalidCredentials,
  ApiException(:final message) => message,
  AccountStorageUnavailableException() =>
    AppLocalizations.of(context).errorNoHomeDirectory,
  CorruptProfileStateException() =>
      AppLocalizations.of(context).noticeCorruptProfileData,
  AppAlreadyOpenException() => AppLocalizations.of(context).errorAppAlreadyOpen,
  StartupRestoreFailure() => AppLocalizations.of(context).errorStartupRestore,
  _ => redactDiagnostic(error),
};

/// Single place all API errors surface to the user.
void showApiError(BuildContext context, Object error) {
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(
    content: Text(apiErrorMessage(context, error)),
    backgroundColor: Theme.of(context).colorScheme.error,
  ));
}

/// Runs an optimistic mutation and surfaces any failure via [showApiError].
/// Fire-and-forget: the caller has already applied the optimistic state, so
/// this only needs to report an error if the future rejects.
void guardMutation(BuildContext context, Future<void> future) {
  future.catchError((Object e) {
    if (context.mounted) {
      showApiError(context, e);
    } else {
      // The widget that issued the mutation is gone (e.g. an optimistic delete
      // removed its own list column), so the snackbar can't be shown — but the
      // failure still happened. Log rather than swallow it silently.
      debugPrint('guardMutation: mutation failed after context unmounted: '
          '${redactDiagnostic(e)}');
    }
  });
}
