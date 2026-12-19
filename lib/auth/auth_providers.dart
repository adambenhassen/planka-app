import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';

import '../api/models.dart';
import '../api/planka_api.dart';
import '../api/repositories.dart';
import '../cache_lifecycle.dart';
import '../cache_purge.dart';
import '../state/envelope_cache.dart';
import 'account_removal.dart';
import 'accounts.dart';

final accountStoreProvider = Provider<AccountStore>((ref) {
  // Mobile has a hardware-backed keystore/keychain — use it. Desktop builds are
  // unsigned locally, so the keychain is unavailable there (errSecMissingEntitlement);
  // fall back to an owner-only file under the app's home dir instead. Linux
  // uses the Secret Service keyring whenever one is reachable.
  final SecureKeyValueStore store = accountKeyValueStoreForPlatform(
    isMobile: Platform.isAndroid || Platform.isIOS,
    isLinux: Platform.isLinux,
    environment: Platform.environment,
    onFallback: (notice) =>
        ref.read(keyringFallbackNoticeProvider.notifier).report(notice),
  );
  return AccountStore(store);
});

String _expiryStorageFailureKind(Object error) => switch (error) {
  PlatformException(:final code) => 'PlatformException($code)',
  FileSystemException(:final osError) when osError != null =>
    'FileSystemException(${osError.errorCode})',
  ProcessException(:final errorCode) => 'ProcessException($errorCode)',
  _ => '${error.runtimeType}',
};

/// Selects the account store for the current platform. Platform flags are
/// parameters so the Linux wiring can be verified without changing the host.
SecureKeyValueStore accountKeyValueStoreForPlatform({
  required bool isMobile,
  required bool isLinux,
  required Map<String, String> environment,
  SecureKeyValueStore keyring = const FlutterSecureKeyValueStore(),
  KeyringFallbackCallback? onFallback,
}) {
  if (isMobile) return keyring;
  if (isLinux) {
    return linuxKeyValueStoreFor(
      environment,
      keyring: keyring,
      onFallback: onFallback,
    );
  }
  return desktopKeyValueStoreFor(environment);
}

final keyringFallbackNoticeProvider =
    NotifierProvider<
      KeyringFallbackNoticeNotifier,
      Set<KeyringFallbackNotice>
    >(
      KeyringFallbackNoticeNotifier.new,
    );

class KeyringFallbackNoticeNotifier
    extends Notifier<Set<KeyringFallbackNotice>> {
  @override
  Set<KeyringFallbackNotice> build() => const {};

  void report(KeyringFallbackNotice notice) {
    if (state.contains(notice)) return;
    state = Set.unmodifiable({...state, notice});
  }

  void dismiss(KeyringFallbackNotice notice) {
    if (!state.contains(notice)) return;
    state = Set.unmodifiable({...state}..remove(notice));
  }
}

void _handleProfileStateException(
  Ref ref,
  CorruptProfileStateException error,
) {
  final notice = error.blocksSignIn
      ? KeyringFallbackNotice.signInBlocked
      : KeyringFallbackNotice.corruptProfileData;
  if (error.blocksSignIn) ref.read(signInBlockedProvider.notifier).block();
  ref.read(keyringFallbackNoticeProvider.notifier).report(notice);
}

/// Desktop store for [environment]. With no home directory it persists nothing,
/// rather than falling back to the system temp directory, where another local
/// user could pre-create the account file.
SecureKeyValueStore desktopKeyValueStoreFor(Map<String, String> environment) {
  final home = _desktopHome(environment);
  if (home == null) return const NoHomeKeyValueStore();
  return FileKeyValueStore(Directory('$home/.planka_app'));
}

/// Linux store for [environment]: the Secret Service keyring when reachable,
/// otherwise the file store from [desktopKeyValueStoreFor]. [keyring] is the
/// keyring the store uses, so tests can inject one.
SecureKeyValueStore linuxKeyValueStoreFor(
  Map<String, String> environment, {
  SecureKeyValueStore keyring = const FlutterSecureKeyValueStore(),
  KeyringFallbackCallback? onFallback,
}) => linuxKeyValueStore(
  home: _desktopHome(environment),
  keyring: keyring,
  onFallback: onFallback,
);

/// HOME, then USERPROFILE. Null when neither is set to a non-empty value.
String? _desktopHome(Map<String, String> environment) {
  for (final key in const ['HOME', 'USERPROFILE']) {
    final value = environment[key];
    if (value != null && value.isNotEmpty) return value;
  }
  return null;
}

final accountsProvider = AsyncNotifierProvider<AccountsNotifier, List<Account>>(
  AccountsNotifier.new,
);

final signInBlockedProvider = NotifierProvider<SignInBlockedNotifier, bool>(
  SignInBlockedNotifier.new,
);

class SignInBlockedNotifier extends Notifier<bool> {
  @override
  bool build() => false;

  void block() => state = true;
}

/// Changes whenever a completed account removal invalidates account-backed
/// state. State providers watch this epoch so their in-memory values cannot
/// outlive the cache purge that removed their account.
final accountStateEpochProvider =
    NotifierProvider<AccountStateEpochNotifier, int>(
      AccountStateEpochNotifier.new,
    );

class AccountStateEpochNotifier extends Notifier<int> {
  final Set<void Function(bool)> _listeners = {};

  @override
  int build() => 0;

  void invalidate({bool preserveSameAccountState = false}) {
    // Clear account-owned state while its current refs are still mounted.
    // Updating the epoch first would dispose those refs before their local
    // barrier callbacks could remove the prior account's value.
    for (final listener in List<void Function(bool)>.of(_listeners)) {
      listener(preserveSameAccountState);
    }
    state++;
  }

  void Function() listen(void Function(bool preserveSameAccountState) listener) {
    _listeners.add(listener);
    return () => _listeners.remove(listener);
  }
}

final imageCacheProvider = Provider<AccountImageCacheManager>(
  (_) => plankaImageCacheManager,
);
final cacheLifecycleProvider = Provider<AccountCacheLifecycle>(
  (_) => accountCacheLifecycle,
);

class AccountsNotifier extends AsyncNotifier<List<Account>> {
  Future<void> _mutationTail = Future<void>.value();
  final _pendingRemovals = <String>{};

  Future<T> _serializeMutation<T>(Future<T> Function() mutation) {
    final previous = _mutationTail;
    final done = Completer<void>();
    _mutationTail = done.future;
    return previous.then((_) async {
      try {
        return await mutation();
      } finally {
        done.complete();
      }
    });
  }

  @override
  Future<List<Account>> build() async {
    final store = ref.read(accountStoreProvider);
    List<Account> accounts;
    try {
      accounts = await store.load();
    } on CorruptProfileStateException catch (error) {
      _handleProfileStateException(ref, error);
      accounts = [];
    }
    final Set<String> removalIntents;
    try {
      removalIntents = await store.loadRemovalFailures();
    } on CorruptProfileStateException catch (error) {
      _handleProfileStateException(ref, error);
      return [];
    }
    _pendingRemovals.addAll(removalIntents);
    final lifecycle = ref.read(cacheLifecycleProvider);
    for (final accountId in removalIntents) {
      lifecycle.restoreRemovalFailure(accountId);
    }
    for (final account in accounts) {
      lifecycle.registerKnown(account.id);
    }
    return accounts;
  }

  Future<void> upsert(Account account) => _serializeMutation(() async {
    // Await the loaded list so a call during loading can't drop stored accounts.
    final current = await future;
    if (ref.read(signInBlockedProvider)) {
      throw const CorruptProfileStateException();
    }
    final list = <Account>[...current]
      ..removeWhere((a) => a.id == account.id)
      ..add(account);
    try {
      await ref.read(accountStoreProvider).save(list);
    } on CorruptProfileStateException catch (error) {
      _handleProfileStateException(ref, error);
      rethrow;
    }
    // A successful removal leaves its old handles permanently closed. Only a
    // newly persisted authenticated account may explicitly reopen that id.
    ref.read(cacheLifecycleProvider).reopen(account.id);
    state = AsyncData(list);
  });

  Future<void> removeExpired(Account expected) => _serializeMutation(() async {
    if (_pendingRemovals.contains(expected.id)) return;
    final store = ref.read(accountStoreProvider);
    if (!store.shouldPruneExpiredAccounts) return;
    final current = await future;
    final list = current
        .where(
          (account) =>
              account.id != expected.id || account.token != expected.token,
        )
        .toList();
    if (list.length == current.length) return;
    await store.save(list);
    state = AsyncData(list);
  });

  Future<void> remove(String accountId) async {
    final accountToDeselect = await _serializeMutation<Account?>(() async {
      final lifecycle = ref.read(cacheLifecycleProvider);
      final store = ref.read(accountStoreProvider);
      Object? firstFailure;
      StackTrace? firstFailureStack;
      final alreadyPending = _pendingRemovals.contains(accountId);
      _pendingRemovals.add(accountId);
      // Persist the removal intent before closing the shared cache barrier. This
      // makes a crash between barrier establishment and purge fail closed on
      // restart.
      try {
        // The durable intent must precede the in-memory barrier. A process crash
        // after the barrier and before this write must not reopen the account.
        await store.markRemovalFailed(accountId);
      } catch (e, s) {
        if (!alreadyPending) _pendingRemovals.remove(accountId);
        throw CachePurgeException.withCause(CacheName.account, e, s);
      }
      // The barrier covers every cache family and every caller that retained a
      // handle before removal began.
      final removalBarrier = lifecycle.beginRemoval(accountId);
      // Keep the target selected until local cleanup commits so the user can
      // switch to another saved account while remote revocation is in flight.
      // The epoch and lifecycle barrier make the target's state and transports
      // unavailable during that window without routing the user through login.
      ref.read(accountStateEpochProvider.notifier).invalidate();
      try {
        await removalBarrier;
      } catch (e, s) {
        firstFailure ??= e;
        firstFailureStack ??= s;
      }
      final list = <Account>[...await future]
        ..removeWhere((a) => a.id == accountId);

      // Both cache families are account-owned. Attempt both even when the first
      // purge fails, and keep the account record until every target is gone so a
      // caller cannot mistake a partial purge for successful removal.
      try {
        await ref.read(envelopeCacheProvider).purgeAccount(accountId);
      } catch (e, s) {
        firstFailure ??= e;
        firstFailureStack ??= s;
      }
      try {
        await ref.read(imageCacheProvider).purgeAccount(accountId);
      } catch (e, s) {
        firstFailure ??= e;
        firstFailureStack ??= s;
      }
      if (firstFailure != null) {
        try {
          await store.markRemovalFailed(accountId);
        } catch (e) {
          debugPrint(
            'CurrentAccountNotifier account removal marker retry failed: '
            '${_expiryStorageFailureKind(e)}',
          );
        }
        throw CachePurgeException.withCause(
          CacheName.account,
          firstFailure,
          firstFailureStack ?? StackTrace.current,
        );
      }

      final accountsBeforeRemoval = <Account>[...await future];
      var accountListSaved = false;
      try {
        await store.save(list);
        accountListSaved = true;
        await store.clearRemovalFailed(accountId);
      } catch (e, s) {
        try {
          await store.markRemovalFailed(accountId);
        } catch (markerError) {
          debugPrint(
            'CurrentAccountNotifier account removal marker restore failed: '
            '${_expiryStorageFailureKind(markerError)}',
          );
          ref
              .read(keyringFallbackNoticeProvider.notifier)
              .report(KeyringFallbackNotice.profileStorageUnavailable);
        }
        if (accountListSaved) {
          try {
            await store.save(accountsBeforeRemoval);
          } catch (restoreError) {
            debugPrint(
              'CurrentAccountNotifier account removal account list restore failed: '
              '${_expiryStorageFailureKind(restoreError)}',
            );
            ref
                .read(keyringFallbackNoticeProvider.notifier)
                .report(KeyringFallbackNotice.profileStorageUnavailable);
            try {
              state = AsyncData(await store.load());
            } on CorruptProfileStateException catch (stateError, stackTrace) {
              _handleProfileStateException(ref, stateError);
              state = stateError.blocksSignIn
                  ? AsyncError<List<Account>>(stateError, stackTrace)
                  : const AsyncData<List<Account>>([]);
            } catch (stateError, stackTrace) {
              debugPrint(
                'CurrentAccountNotifier account removal account list reload '
                'failed: ${_expiryStorageFailureKind(stateError)}',
              );
              state = AsyncError<List<Account>>(stateError, stackTrace);
            }
          }
        }
        throw CachePurgeException.withCause(CacheName.account, e, s);
      }
      state = AsyncData(list);
      lifecycle.completeRemoval(accountId);
      _pendingRemovals.remove(accountId);
      final current = ref.read(currentAccountProvider);
      return current != null && current.id == accountId ? current : null;
    });
    // Expiry takes the selection queue before the mutation queue. Release the
    // mutation queue before entering selection so the queues cannot deadlock.
    if (accountToDeselect != null) {
      await ref
          .read(currentAccountProvider.notifier)
          .selectIfCurrent(accountToDeselect, null, invalidateState: false);
    }
  }
}

final currentAccountProvider =
    NotifierProvider<CurrentAccountNotifier, Account?>(
      CurrentAccountNotifier.new,
    );

final accountApiFactoryProvider = Provider<AccountRemovalApiFactory>(
  (ref) => (account) => PlankaApi(account.serverUrl, account.token),
);

final accountRemovalProvider = Provider<AccountRemovalCoordinator>((ref) {
  return AccountRemovalCoordinator(
    apiFactory: ref.read(accountApiFactoryProvider),
    removeLocally: (accountId) =>
        ref.read(accountsProvider.notifier).remove(accountId),
    invalidateProviders: (accountId) {
      // Selected-account removal already invalidates before purge. Keep the
      // coordinator callback for direct/local-removal flows, while avoiding a
      // second epoch transition after the selected account is detached.
      if (ref.read(currentAccountProvider)?.id == accountId) {
        ref.read(accountStateEpochProvider.notifier).invalidate();
      }
    },
  );
});

class CurrentAccountNotifier extends Notifier<Account?> {
  Future<void> _selectionTail = Future<void>.value();

  @override
  Account? build() => null;

  Future<void> restore() async {
    final store = ref.read(accountStoreProvider);
    final String? id;
    try {
      id = await store.readCurrentId();
    } on CorruptProfileStateException catch (error) {
      _handleProfileStateException(ref, error);
      return;
    }
    if (ref.read(signInBlockedProvider)) return;
    if (id == null) return;
    final accounts = await ref.read(accountsProvider.future);
    final restored = accounts.where((a) => a.id == id).firstOrNull;
    if (restored != null) {
      await _enqueueSelection(
        () => _selectNow(
          restored,
          invalidateState: true,
          persistCurrentId: false,
        ),
      );
    }
  }

  Future<void> select(Account? account, {bool invalidateState = true}) {
    return _enqueueSelection(
      () => _selectNow(account, invalidateState: invalidateState),
    );
  }

  /// Selects [account] only if [expected] is still the live account when this
  /// operation reaches the serialized transition queue. This prevents a
  /// removal or stale transport callback from signing out a replacement that
  /// was queued while the outgoing account was being evicted.
  Future<void> selectIfCurrent(
    Account expected,
    Account? account, {
    bool invalidateState = true,
  }) {
    return _enqueueSelection(() async {
      if (!_sameAccount(state, expected)) return;
      await _selectNow(account, invalidateState: invalidateState);
    });
  }

  /// Expires [expected] only if it remains current when the queued transition
  /// runs. The expiration marker is committed immediately before the null
  /// selection so a delayed store write cannot build login without it.
  Future<void> expireIfCurrent(Account expected) {
    return _enqueueSelection(() async {
      if (!_sameAccount(state, expected)) return;
      try {
        try {
          await ref.read(accountsProvider.notifier).removeExpired(expected);
        } on PlatformException catch (error) {
          _reportPruningFailure(error);
        } on MissingPluginException catch (error) {
          _reportPruningFailure(error);
        } on FileSystemException catch (error) {
          _reportPruningFailure(error);
        } on ProcessException catch (error) {
          _reportPruningFailure(error);
        } on AppAlreadyOpenException catch (error) {
          _reportPruningFailure(error);
        } on AccountStorageUnavailableException catch (error) {
          _reportPruningFailure(error);
        } on CorruptProfileStateException catch (error) {
          _reportPruningFailure(error);
        }
      } finally {
        try {
          await _selectNow(
            null,
            invalidateState: true,
            beforePublish: () =>
                ref.read(authExpiredProvider.notifier).expire(expected),
          );
        } on PlatformException catch (error) {
          _reportExpiredAccountSelectionFailure(error);
        } on MissingPluginException catch (error) {
          _reportExpiredAccountSelectionFailure(error);
        } on FileSystemException catch (error) {
          _reportExpiredAccountSelectionFailure(error);
        } on ProcessException catch (error) {
          _reportExpiredAccountSelectionFailure(error);
        } on AppAlreadyOpenException catch (error) {
          _reportExpiredAccountSelectionFailure(error);
        } on AccountStorageUnavailableException catch (error) {
          _reportExpiredAccountSelectionFailure(error);
        } on CorruptProfileStateException catch (error) {
          _reportExpiredAccountSelectionFailure(error);
        }
      }
    });
  }

  void _reportExpiredAccountSelectionFailure(Object error) {
    debugPrint(
      'CurrentAccountNotifier expired-account selection failed: '
      '${_expiryStorageFailureKind(error)}',
    );
    ref
        .read(keyringFallbackNoticeProvider.notifier)
        .report(KeyringFallbackNotice.expiredAccountSelectionFailed);
  }

  void _reportPruningFailure(Object error) {
    debugPrint(
      'CurrentAccountNotifier expired-account pruning failed: '
      '${_expiryStorageFailureKind(error)}',
    );
    ref
        .read(keyringFallbackNoticeProvider.notifier)
        .report(KeyringFallbackNotice.expiredAccountPruningFailed);
  }

  Future<void> _enqueueSelection(Future<void> Function() task) {
    final operation = _selectionTail.then(
      (_) => task(),
    );
    _selectionTail = operation.then<void>(
      (_) {},
      onError: (Object _, StackTrace __) {},
    );
    return operation;
  }

  bool _sameAccount(Account? current, Account expected) =>
      current != null &&
      current.id == expected.id &&
      current.serverUrl == expected.serverUrl &&
      current.token == expected.token;

  Future<void> _selectNow(
    Account? account, {
    required bool invalidateState,
    bool persistCurrentId = true,
    void Function()? beforePublish,
  }) async {
    if (account != null && ref.read(signInBlockedProvider)) {
      throw const CorruptProfileStateException();
    }
    final previous = state;
    final credentialsChanged = previous == null
        ? account != null
        : account == null ||
            previous.id != account.id ||
            previous.serverUrl != account.serverUrl ||
            previous.token != account.token;
    if (invalidateState && credentialsChanged) {
      ref.read(accountStateEpochProvider.notifier).invalidate(
        preserveSameAccountState:
            previous != null &&
            account != null &&
            previous.id == account.id,
      );
    }
    if (previous != null && credentialsChanged) {
      await ref.read(imageCacheProvider).evictDecodedAccount(previous.id);
    }
    beforePublish?.call();
    state = account;
    final store = ref.read(accountStoreProvider);
    if (persistCurrentId) await store.writeCurrentId(account?.id);
  }

  /// Completes login for an already-authenticated [api]: fetches the profile,
  /// assembles and stores the account, then selects it. Keeps the repository
  /// and model layers out of the login UI.
  Future<void> signIn(PlankaApi api, String serverUrl) async {
    if (ref.read(signInBlockedProvider)) {
      throw const CorruptProfileStateException();
    }
    final me = PlankaUser.fromJson((await PlankaRepo(api).me()).item);
    final account = Account(
      serverUrl: serverUrl,
      token: api.token!,
      userId: me.id,
      displayName: me.name.isNotEmpty ? me.name : (me.username ?? ''),
    );
    await ref.read(accountsProvider.notifier).upsert(account);
    await select(account);
  }
}

/// Set when a request 401s with a token: the session expired.
/// Carries the expired account so the login screen can prefill.
final authExpiredProvider = NotifierProvider<AuthExpiredNotifier, Account?>(
  AuthExpiredNotifier.new,
);

class AuthExpiredNotifier extends Notifier<Account?> {
  @override
  Account? build() => null;

  void expire(Account account) => state = account;
  void clear() => state = null;
}

/// Builds an unauthenticated API client for an arbitrary server URL — used by
/// the login flow before an account exists. A provider so tests can inject a
/// fake API.
final apiFactoryProvider = Provider<PlankaApi Function(String serverUrl)>(
  (ref) =>
      (url) => PlankaApi(url, null),
);

final apiProvider = Provider<PlankaApi>((ref) {
  ref.watch(accountStateEpochProvider);
  final account = ref.watch(currentAccountProvider);
  if (account == null) throw StateError('No account selected');
  if (!ref.read(cacheLifecycleProvider).isUsable(account.id)) {
    throw AccountCacheClosedException();
  }
  return PlankaApi(
    account.serverUrl,
    account.token,
    onUnauthorized: () {
      unawaited(
        ref.read(currentAccountProvider.notifier).expireIfCurrent(account),
      );
    },
  );
});
