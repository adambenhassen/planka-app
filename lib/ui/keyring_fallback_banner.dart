import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../auth/accounts.dart';
import '../auth/auth_providers.dart';
import '../l10n/gen/app_localizations.dart';

/// Keeps the active profile's keyring fallback visible while the app runs.
class KeyringFallbackBanner extends ConsumerWidget {
  const KeyringFallbackBanner({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final notice = ref.watch(keyringFallbackNoticeProvider);
    final l10n = AppLocalizations.of(context);
    final message = switch (notice) {
      null => null,
      KeyringFallbackNotice.usingFileStorage => l10n.noticeKeyringFileFallback,
      KeyringFallbackNotice.profileStorageUnavailable =>
        l10n.noticeProfileStorageUnavailable,
      KeyringFallbackNotice.savedAccountsUnavailable =>
        l10n.noticeSavedAccountsUnavailable,
      KeyringFallbackNotice.corruptProfileData => l10n.noticeCorruptProfileData,
      KeyringFallbackNotice.signInBlocked => l10n.noticeSignInBlocked,
      KeyringFallbackNotice.expiredAccountPruningFailed =>
        l10n.noticeExpiredAccountPruningFailed,
    };

    return Column(
      children: [
        message == null
            ? const SizedBox.shrink()
            : MaterialBanner(
                content: Text(message),
                actions: [
                  TextButton(
                    onPressed: ref
                        .read(keyringFallbackNoticeProvider.notifier)
                        .dismiss,
                    child: Text(l10n.actionClose),
                  ),
                ],
              ),
        Expanded(child: child),
      ],
    );
  }
}
