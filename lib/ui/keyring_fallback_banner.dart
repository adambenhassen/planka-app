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
    final notices = ref.watch(keyringFallbackNoticeProvider);
    final notice = notices.isEmpty
        ? null
        : notices.reduce(
            (first, next) =>
                first.priority >= next.priority ? first : next,
          );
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
      KeyringFallbackNotice.expiredAccountSelectionFailed =>
        l10n.noticeExpiredAccountSelectionFailed,
    };

    return Column(
      children: [
        message == null
            ? const SizedBox.shrink()
            : MaterialBanner(
                content: Text(message),
                actions: [
                  TextButton(
                    onPressed: () {
                      final current = notice;
                      if (current != null) {
                        ref
                            .read(keyringFallbackNoticeProvider.notifier)
                            .dismiss(current);
                      }
                    },
                    child: Text(l10n.actionClose),
                  ),
                ],
              ),
        Expanded(child: child),
      ],
    );
  }
}
