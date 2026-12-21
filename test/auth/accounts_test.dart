import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:file/file.dart' as file;
import 'package:file/local.dart' as local;
import 'package:file/memory.dart' as file_memory;
import 'package:flutter/foundation.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:planka_app/api/planka_api.dart';
import 'package:planka_app/api/envelope.dart';
import 'package:planka_app/api/planka_socket.dart';
import 'package:planka_app/auth/account_removal.dart';
import 'package:planka_app/auth/auth_providers.dart';
import 'package:planka_app/auth/accounts.dart';
import 'package:planka_app/cache_lifecycle.dart';
import 'package:planka_app/cache_permissions.dart';
import 'package:planka_app/cache_purge.dart';
import 'package:planka_app/state/board_state.dart';
import 'package:planka_app/state/envelope_cache.dart';
import 'package:planka_app/state/projects_state.dart';
import 'package:planka_app/state/user_socket.dart';

AccountCacheLocationProvider _cacheLocationFor(Directory directory) =>
    () async => CacheSupportLocation.forTestOverride(directory);

AccountCacheRepositoryFactory _cacheRepositoryAt(Directory directory) =>
    (namespace) => JsonCacheInfoRepository.withFile(
      local.LocalFileSystem().file(p.join(directory.path, '$namespace.json')),
    );

class FakeStorage extends SecureKeyValueStore implements TemporaryFileCleaner {
  final Map<String, String> data = {};
  final List<String> writes = [];
  @override
  Future<String?> read(String key) async => data[key];
  @override
  Future<void> write(String key, String value) async {
    writes.add(key);
    data[key] = value;
  }
  @override
  Future<void> delete(String key) async => data.remove(key);
  @override
  Future<void> removeTemporaryFiles() async {}
}

class _FailingStorage extends FakeStorage {
  var failNextWrite = false;
  String? failWriteKey;

  @override
  Future<void> write(String key, String value) async {
    if (failNextWrite || key == failWriteKey) {
      failNextWrite = false;
      throw StateError('durable account save failed');
    }
    await super.write(key, value);
  }
}

class _UnavailableKeyring extends FakeStorage {
  var reachable = false;

  void _checkReachable() {
    if (!reachable) throw PlatformException(code: 'keyring-unavailable');
  }

  @override
  Future<String?> read(String key) async {
    _checkReachable();
    return super.read(key);
  }

  @override
  Future<void> write(String key, String value) async {
    _checkReachable();
    await super.write(key, value);
  }

  @override
  Future<void> delete(String key) async {
    _checkReachable();
    await super.delete(key);
  }
}

class _FailOnceStagedAccountsReadStorage extends FakeStorage {
  var failStagedAccountsRead = true;

  @override
  Future<String?> read(String key) async {
    if (key == 'staged.accounts' && failStagedAccountsRead) {
      failStagedAccountsRead = false;
      throw FileSystemException('temporary staged read failure', key);
    }
    return super.read(key);
  }
}

class _FailOnceRemovalReadKeyring extends FakeStorage {
  var failRemovalRead = true;

  @override
  Future<String?> read(String key) async {
    if (key == 'accountRemovalFailures' && failRemovalRead) {
      failRemovalRead = false;
      throw PlatformException(code: 'temporary-keyring-read-failure');
    }
    return super.read(key);
  }
}

class _FailOnceDeleteStorage extends FakeStorage {
  final failedDelete = Completer<void>();
  String? failDeleteKey;

  @override
  Future<void> delete(String key) async {
    if (key == failDeleteKey) {
      failDeleteKey = null;
      if (!failedDelete.isCompleted) failedDelete.complete();
      throw FileSystemException('temporary delete failure', key);
    }
    await super.delete(key);
  }
}

class _GatedRemovalIntentStorage extends FakeStorage {
  final removalIntentWriteStarted = Completer<void>();
  final releaseRemovalIntentWrite = Completer<void>();
  var _gateFirstWrite = true;

  @override
  Future<void> write(String key, String value) async {
    if (key == 'accountRemovalFailures' && _gateFirstWrite) {
      _gateFirstWrite = false;
      removalIntentWriteStarted.complete();
      await releaseRemovalIntentWrite.future;
    }
    await super.write(key, value);
  }
}

class _PauseAfterRemovalLifecycle extends AccountCacheLifecycle {
  final reachedBarrier = Completer<void>();
  final releaseBarrier = Completer<void>();

  @override
  Future<void> beginRemoval(String accountId) async {
    await super.beginRemoval(accountId);
    if (!reachedBarrier.isCompleted) reachedBarrier.complete();
    await releaseBarrier.future;
  }
}

class _FailingRemovalLifecycle extends AccountCacheLifecycle {
  @override
  Future<void> beginRemoval(String accountId) async {
    await super.beginRemoval(accountId);
    throw StateError('removal barrier failed');
  }
}

class _FailSecondRemovalMarkerWriteStorage extends FakeStorage {
  var removalMarkerWrites = 0;

  @override
  Future<void> write(String key, String value) async {
    if (key == 'accountRemovalFailures') {
      removalMarkerWrites++;
      if (removalMarkerWrites == 2) {
        throw StateError('private marker retry detail');
      }
    }
    await super.write(key, value);
  }
}

class _FailingRemovalRollbackStorage extends FakeStorage {
  var accountWrites = 0;
  var removalMarkerWrites = 0;

  @override
  Future<void> write(String key, String value) async {
    if (key == 'accounts') {
      accountWrites++;
      if (accountWrites == 3) {
        throw StateError('private account restore detail');
      }
    }
    if (key == 'accountRemovalFailures') {
      removalMarkerWrites++;
      if (removalMarkerWrites == 2) {
        throw StateError('private marker restore detail');
      }
    }
    await super.write(key, value);
  }

  @override
  Future<void> delete(String key) async {
    if (key == 'accountRemovalFailures') {
      throw StateError('primary removal marker clear failed');
    }
    await super.delete(key);
  }
}

class _DelayedStorage extends FakeStorage {
  @override
  Future<String?> read(String key) =>
      Future<String?>.delayed(Duration.zero, () => data[key]);

  @override
  Future<void> write(String key, String value) =>
      Future<void>.delayed(Duration.zero, () => data[key] = value);
}

class _GatedCurrentIdStorage extends FakeStorage {
  final deleteStarted = Completer<void>();
  final releaseDelete = Completer<void>();

  @override
  Future<void> delete(String key) async {
    if (key == 'currentAccountId') {
      if (!deleteStarted.isCompleted) deleteStarted.complete();
      await releaseDelete.future;
    }
    await super.delete(key);
  }
}

class _ConcurrentAccountStorage extends FakeStorage {
  var coordinateAccountWrites = false;
  var accountWriteCount = 0;
  final firstWriteStarted = Completer<void>();
  final secondWriteStarted = Completer<void>();
  final allowFirstWrite = Completer<void>();
  final allowSecondWrite = Completer<void>();

  @override
  Future<void> write(String key, String value) async {
    if (!coordinateAccountWrites || key != 'accounts') {
      await super.write(key, value);
      return;
    }
    accountWriteCount++;
    if (accountWriteCount == 1) {
      firstWriteStarted.complete();
      await allowFirstWrite.future;
    } else if (accountWriteCount == 2) {
      secondWriteStarted.complete();
      await allowSecondWrite.future;
    }
    await super.write(key, value);
  }
}

class _RecordingEnvelopeCache extends EnvelopeCache {
  _RecordingEnvelopeCache({bool shouldFail = false, int? failuresRemaining})
    : failuresRemaining = failuresRemaining ?? (shouldFail ? 1 : 0);

  int failuresRemaining;
  final purgedAccountIds = <String>[];

  @override
  Future<void> purgeAccount(String accountId) async {
    purgedAccountIds.add(accountId);
    if (failuresRemaining > 0) {
      failuresRemaining--;
      throw StateError('secret-access-token');
    }
  }
}

class _FailOnceEnvelopeCache extends EnvelopeCache {
  _FailOnceEnvelopeCache({
    required Directory directory,
    required super.lifecycle,
  }) : super(directory: directory);

  var failNextPurge = true;

  @override
  Future<void> purgeAccount(String accountId) async {
    if (failNextPurge) {
      failNextPurge = false;
      throw StateError('metadata purge failed');
    }
    await super.purgeAccount(accountId);
  }
}

class _MemoryMediaCache implements BaseCacheManager {
  final _files = file_memory.MemoryFileSystem();

  @override
  Future<file.File> getSingleFile(
    String url, {
    String? key,
    Map<String, String>? headers,
  }) => throw UnimplementedError();

  @override
  Stream<FileInfo> getFile(
    String url, {
    String? key,
    Map<String, String>? headers,
  }) => const Stream.empty();

  @override
  Stream<FileResponse> getFileStream(
    String url, {
    String? key,
    Map<String, String>? headers,
    bool withProgress = false,
  }) => const Stream.empty();

  @override
  Future<FileInfo> downloadFile(
    String url, {
    String? key,
    Map<String, String>? authHeaders,
    bool force = false,
  }) => throw UnimplementedError();

  @override
  Future<FileInfo?> getFileFromCache(
    String key, {
    bool ignoreMemCache = false,
  }) async => null;

  @override
  Future<FileInfo?> getFileFromMemory(String key) async => null;

  @override
  Future<file.File> putFile(
    String url,
    Uint8List fileBytes, {
    String? key,
    String? eTag,
    Duration maxAge = const Duration(days: 30),
    String fileExtension = 'file',
  }) async {
    final result = _files.file('/${key ?? url}');
    await result.parent.create(recursive: true);
    await result.writeAsBytes(fileBytes);
    return result;
  }

  @override
  Future<file.File> putFileStream(
    String url,
    Stream<List<int>> source, {
    String? key,
    String? eTag,
    Duration maxAge = const Duration(days: 30),
    String fileExtension = 'file',
  }) async => putFile(
    url,
    Uint8List.fromList(await source.expand((chunk) => chunk).toList()),
    key: key,
    eTag: eTag,
    maxAge: maxAge,
    fileExtension: fileExtension,
  );

  @override
  Future<void> removeFile(String key) async {}

  @override
  Future<void> emptyCache() async {}

  @override
  Future<void> dispose() async {}
}

class _RecordingImageCache extends AccountImageCacheManager {
  _RecordingImageCache({this.failuresRemaining = 0, super.lifecycle})
    : super(createManager: (_) => _MemoryMediaCache());

  int failuresRemaining;
  final purgedAccountIds = <String>[];

  @override
  Future<void> purgeAccount(String accountId) async {
    purgedAccountIds.add(accountId);
    if (failuresRemaining > 0) {
      failuresRemaining--;
      throw StateError('secret-access-token');
    }
  }
}

class _GatedImageCache extends AccountImageCacheManager {
  _GatedImageCache({
    required AccountImageCacheEvictor evictImageKey,
    super.lifecycle,
  }) : super(
         createManager: (_) => _MemoryMediaCache(),
         evictImageKey: evictImageKey,
       );

  @override
  Future<void> purgeAccount(String accountId) async {}
}

class _LogoutApi extends PlankaApi {
  _LogoutApi(super.serverUrl, super.token);

  @override
  Future<void> logout() async {}
}

class _GatedLogoutApi extends PlankaApi {
  _GatedLogoutApi(super.serverUrl, super.token);

  final started = Completer<void>();
  final release = Completer<void>();

  @override
  Future<void> logout() async {
    if (!started.isCompleted) started.complete();
    await release.future;
  }
}

class _RecordingSocket extends PlankaSocket {
  _RecordingSocket(super.serverUrl, super.token);

  var disposed = false;

  @override
  Stream<SocketEvent> get events => const Stream.empty();

  @override
  Stream<bool> get connected => const Stream.empty();

  @override
  Future<void> connect() async {}

  @override
  Future<void> subscribeUser() async {}

  @override
  void dispose() => disposed = true;
}

// Keep loopback HTTP tests real while cache tests mock plugin channels.
class _AccountsTestBinding extends AutomatedTestWidgetsFlutterBinding {
  @override
  bool get overrideHttpClient => false;
}

void main() {
  _AccountsTestBinding();

  test(
    'removal after support becomes shared preserves the other account cache',
    () async {
      if (!Platform.isLinux) return;
      final root = Directory(
        p.join(
          Directory.current.path,
          '.dart_tool',
          'account_remove_restart_${pid}_${DateTime.now().microsecondsSinceEpoch}',
        ),
      )..createSync(recursive: true);
      addTearDown(() => root.delete(recursive: true));
      final dataHome = Directory(p.join(root.path, 'xdg-data'))..createSync();
      await Process.run('chmod', ['755', dataHome.path]);
      final support = Directory(p.join(dataHome.path, 'app.planka.planka_app'))
        ..createSync();
      final home = Directory(p.join(root.path, 'home'))..createSync();
      final fallback = Directory(
        p.join(home.path, '.cache', 'app.planka.planka_app'),
      );

      final accountA = Account(
        serverUrl: 'https://fallback-removal.example',
        token: 'fallback-a-token',
        userId: 'a',
        displayName: 'A',
      );
      final accountB = Account(
        serverUrl: accountA.serverUrl,
        token: 'fallback-b-token',
        userId: 'b',
        displayName: 'B',
      );
      Directory boardBucket(Account account) => Directory(
        p.join(
          fallback.path,
          'envelope_cache',
          'account-${sha256.convert(utf8.encode(account.id))}',
        ),
      );
      Directory imageNamespace(Account account) => Directory(
        p.join(
          fallback.path,
          'planka-images-${sha256.convert(utf8.encode(account.id))}',
        ),
      );
      final realPlatform = cachePlatformName;
      final realDataHome = linuxXdgDataHomePath;
      final realHome = homeDirectory;
      final realFallback = cacheFallbackDirectory;
      final realGroupProcess = cachePrimaryGroupProcess;
      addTearDown(() {
        cachePlatformName = realPlatform;
        linuxXdgDataHomePath = realDataHome;
        homeDirectory = realHome;
        cacheFallbackDirectory = realFallback;
        cachePrimaryGroupProcess = realGroupProcess;
      });
      cachePlatformName = () => 'linux';
      linuxXdgDataHomePath = () => dataHome.path;
      homeDirectory = () => home.path;
      cacheFallbackDirectory = (_) async => fallback;
      cachePrimaryGroupProcess = (executable, arguments) async =>
          ProcessResult(
            0,
            0,
            executable == 'id' ? 'primary-group\n' : 'other-group\n',
            '',
          );
      resetCachePermissionProcessStateForTesting();

      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        return switch (call.method) {
          'getApplicationSupportDirectory' => support.path,
          'getTemporaryDirectory' => root.path,
          _ => null,
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final seedLifecycle = AccountCacheLifecycle();
      final seedBoards = EnvelopeCache(
        lifecycle: seedLifecycle,
      );
      for (final account in [accountA, accountB]) {
        await seedBoards.put(
          '${account.id}-projects',
          Envelope.parse({
            'item': {
              'id': 'board-${account.userId}',
              'name': 'cached board ${account.userId}',
            },
          }),
        );
      }
      final seedImages = AccountImageCacheManager(
        lifecycle: seedLifecycle,
      );
      for (final account in [accountA, accountB]) {
        final url = 'https://fallback-removal.example/${account.userId}.png';
        await seedImages
            .forAccount(account.id)
            .putFile(
          url,
          Uint8List.fromList(account.userId.codeUnits),
          key: plankaImageCacheKey(account.id, url),
        );
      }
      await seedImages.dispose();
      final indexName = '${p.basename(imageNamespace(accountA).path)}.json';
      final leftovers = [
        '$indexName.corrupt-123455',
        '$indexName.123456.7.tmp',
      ];
      for (final name in leftovers) {
        File(p.join(support.path, name)).writeAsStringSync('old index');
      }
      final registry = Directory(
        p.join(home.path, '.local', 'share', '.planka-cache-support-roots'),
      );
      expect(registry.listSync(), hasLength(1));
      await Process.run('chmod', ['775', dataHome.path]);
      resetCachePermissionProcessStateForTesting();
      expect((await prepareCacheSupportDirectory()).path, fallback.path);
      expect(registry.listSync(), isEmpty);
      for (final name in leftovers) {
        expect(File(p.join(support.path, name)).existsSync(), isFalse);
        final migrated = File(p.join(fallback.path, name));
        expect(migrated.readAsStringSync(), 'old index');
        expect(migrated.statSync().mode & 0x1FF, 0x180);
      }
      resetCachePermissionProcessStateForTesting();

      final store = AccountStore(FakeStorage());
      await store.save([accountA, accountB]);
      final lifecycle = AccountCacheLifecycle();
      final envelopes = EnvelopeCache(lifecycle: lifecycle);
      final images = AccountImageCacheManager(lifecycle: lifecycle);
      final container = ProviderContainer(
        overrides: [
          accountStoreProvider.overrideWithValue(store),
          envelopeCacheProvider.overrideWithValue(envelopes),
          imageCacheProvider.overrideWithValue(images),
          cacheLifecycleProvider.overrideWithValue(lifecycle),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(images.dispose);
      await container.read(accountsProvider.future);

      await container.read(accountsProvider.notifier).remove(accountA.id);

      expect((await store.load()).map((account) => account.id), [accountB.id]);
      expect(boardBucket(accountA).existsSync(), isFalse);
      for (final name in leftovers) {
        expect(File(p.join(fallback.path, name)).existsSync(), isFalse);
      }
      expect(imageNamespace(accountA).existsSync(), isFalse);
      expect(
        File('${imageNamespace(accountA).path}.json').existsSync(),
        isFalse,
      );
      expect(boardBucket(accountB).existsSync(), isTrue);
      expect(imageNamespace(accountB).existsSync(), isTrue);
      expect(
        File('${imageNamespace(accountB).path}.json').existsSync(),
        isTrue,
      );

      resetCachePermissionProcessStateForTesting();
      final relaunchedBoards = EnvelopeCache(lifecycle: lifecycle);
      final offlineBoard = await relaunchedBoards.get(
        '${accountB.id}-projects',
      );
      expect(offlineBoard?.item['name'], 'cached board b');

      final relaunchedImages = AccountImageCacheManager(lifecycle: lifecycle);
      addTearDown(relaunchedImages.dispose);
      final imageUrl =
          'https://fallback-removal.example/${accountB.userId}.png';
      final offlineImage = await relaunchedImages
          .forAccount(accountB.id)
          .getFileFromCache(
            plankaImageCacheKey(accountB.id, imageUrl),
            ignoreMemCache: true,
          );
      expect(offlineImage, isNotNull);
      expect(await offlineImage!.file.readAsBytes(), accountB.userId.codeUnits);
    },
  );

  test(
    'account removal succeeds when unrelated shared cache data is foreign-owned',
    () async {
      if (!Platform.isLinux) return;
      final root = Directory(
        p.join(
          Directory.current.path,
          '.dart_tool',
          'account_remove_foreign_${pid}_${DateTime.now().microsecondsSinceEpoch}',
        ),
      )..createSync(recursive: true);
      addTearDown(() => root.delete(recursive: true));
      final dataHome = Directory(p.join(root.path, 'shared-data'))
        ..createSync();
      final support = Directory(p.join(dataHome.path, 'app.planka.planka_app'))
        ..createSync();
      await Process.run('chmod', ['775', dataHome.path]);
      final home = Directory(p.join(root.path, 'home'))..createSync();
      final fallback = Directory(
        p.join(home.path, '.cache', 'app.planka.planka_app'),
      )..createSync(recursive: true);
      await Process.run('chmod', ['700', fallback.path]);

      final accountA = Account(
        serverUrl: 'https://foreign-removal.example',
        token: 'foreign-removal-a-token',
        userId: 'a',
        displayName: 'A',
      );
      final accountB = Account(
        serverUrl: accountA.serverUrl,
        token: 'foreign-removal-b-token',
        userId: 'b',
        displayName: 'B',
      );
      Directory boardBucket(Account account) => Directory(
        p.join(
          fallback.path,
          'envelope_cache',
          'account-${sha256.convert(utf8.encode(account.id))}',
        ),
      );
      Directory imageNamespace(Account account) => Directory(
        p.join(
          fallback.path,
          'planka-images-${sha256.convert(utf8.encode(account.id))}',
        ),
      );
      final targetBucket = boardBucket(accountA)..createSync(recursive: true);
      File(p.join(targetBucket.path, 'board.json')).writeAsStringSync('A');
      final foreignBoard = File(
        p.join(
          support.path,
          'envelope_cache',
          'account-${sha256.convert(utf8.encode(accountB.id))}',
          'foreign-board.json',
        ),
      )..createSync(recursive: true);
      foreignBoard.writeAsStringSync('keep');
      for (final account in [accountA, accountB]) {
        final namespace = imageNamespace(account)..createSync(recursive: true);
        File(
          p.join(namespace.path, 'image.bin'),
        ).writeAsStringSync(account.userId);
        File('${namespace.path}.json').writeAsStringSync('[]');
      }

      final realPlatform = cachePlatformName;
      final realDataHome = linuxXdgDataHomePath;
      final realHome = homeDirectory;
      final realFallback = cacheFallbackDirectory;
      final realOwnership = cacheOwnershipProcess;
      final realGroupProcess = cachePrimaryGroupProcess;
      addTearDown(() {
        cachePlatformName = realPlatform;
        linuxXdgDataHomePath = realDataHome;
        homeDirectory = realHome;
        cacheFallbackDirectory = realFallback;
        cacheOwnershipProcess = realOwnership;
        cachePrimaryGroupProcess = realGroupProcess;
      });
      cachePlatformName = () => 'linux';
      linuxXdgDataHomePath = () => dataHome.path;
      homeDirectory = () => home.path;
      cacheFallbackDirectory = (_) async => fallback;
      cachePrimaryGroupProcess = (executable, arguments) async =>
          ProcessResult(
            0,
            0,
            executable == 'id' ? 'primary-group\n' : 'other-group\n',
            '',
          );
      resetCachePermissionProcessStateForTesting();
      final uid = (await Process.run('id', ['-u'])).stdout.toString().trim();
      final foreignUid = int.parse(uid) == 0 ? '1' : '0';
      cacheOwnershipProcess = (executable, arguments) async {
        if (executable == 'id') return ProcessResult(0, 0, '$uid\n', '');
        if (executable == 'stat') {
          final paths = arguments.skip(3).toList();
          return ProcessResult(
            0,
            0,
            paths
                .map(
                  (path) =>
                      p.equals(path, foreignBoard.path) ? foreignUid : uid,
                )
                .join('\n'),
            '',
          );
        }
        return realOwnership(executable, arguments);
      };

      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        return switch (call.method) {
          'getApplicationSupportDirectory' => support.path,
          'getTemporaryDirectory' => root.path,
          _ => null,
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final store = AccountStore(FakeStorage());
      await store.save([accountA, accountB]);
      final lifecycle = AccountCacheLifecycle();
      final images = AccountImageCacheManager(lifecycle: lifecycle);
      final container = ProviderContainer(
        overrides: [
          accountStoreProvider.overrideWithValue(store),
          envelopeCacheProvider.overrideWithValue(
            EnvelopeCache(lifecycle: lifecycle),
          ),
          imageCacheProvider.overrideWithValue(images),
          cacheLifecycleProvider.overrideWithValue(lifecycle),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(images.dispose);
      await container.read(accountsProvider.future);

      await container.read(accountsProvider.notifier).remove(accountA.id);

      expect((await store.load()).map((account) => account.id), [accountB.id]);
      expect(targetBucket.existsSync(), isFalse);
      expect(foreignBoard.readAsStringSync(), 'keep');
      expect(imageNamespace(accountA).existsSync(), isFalse);
      expect(
        File('${imageNamespace(accountA).path}.json').existsSync(),
        isFalse,
      );
      expect(imageNamespace(accountB).existsSync(), isTrue);
      expect(
        File('${imageNamespace(accountB).path}.json').existsSync(),
        isTrue,
      );
    },
  );

  test(
    'account removal clears the selected account after local cleanup',
      () async {
    final accountA = Account(
      serverUrl: 'https://selected-removal.example',
      token: 'selected-removal-a-token',
      userId: 'a',
      displayName: 'A',
    );
    final accountB = Account(
      serverUrl: 'https://selected-removal.example',
      token: 'selected-removal-b-token',
      userId: 'b',
      displayName: 'B',
    );
    final storage = FakeStorage();
    final store = AccountStore(storage);
    await store.save([accountA, accountB]);
    final lifecycle = AccountCacheLifecycle();
    final images = _RecordingImageCache(lifecycle: lifecycle);
    final container = ProviderContainer(
      overrides: [
        accountStoreProvider.overrideWithValue(store),
        envelopeCacheProvider.overrideWithValue(_RecordingEnvelopeCache()),
        imageCacheProvider.overrideWithValue(images),
        cacheLifecycleProvider.overrideWithValue(lifecycle),
        accountApiFactoryProvider.overrideWithValue(
          (account) => _LogoutApi(account.serverUrl, account.token),
        ),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(images.dispose);

    await container.read(accountsProvider.future);
    await container.read(currentAccountProvider.notifier).select(accountA);
    final epochBefore = container.read(accountStateEpochProvider);

      final result = await container
          .read(accountRemovalProvider)
          .remove(accountA);

    expect(result.status, AccountRemovalStatus.removed);
    expect(container.read(currentAccountProvider), isNull);
    expect(container.read(accountStateEpochProvider), epochBefore + 1);
    expect(
      container.read(accountsProvider).value?.map((account) => account.id),
      [accountB.id],
    );
    expect(images.purgedAccountIds, [accountA.id]);
    },
  );

  test(
    'a 401 logs out the selected account and evicts decoded media',
      () async {
    final server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((request) {
      request.response.statusCode = 401;
      request.response.headers.contentType = ContentType.json;
      request.response.write('{"message":"server secret"}');
      request.response.close();
    });
    addTearDown(() => server.close());

    final account = Account(
      serverUrl: 'http://127.0.0.1:${server.port}',
      token: 'expired-token',
      userId: 'u1',
      displayName: 'Expired',
    );
    final storage = FakeStorage();
    final store = AccountStore(storage);
    await store.save([account]);
    final lifecycle = AccountCacheLifecycle();
    final evicted = <Object>[];
    final images = AccountImageCacheManager(
      lifecycle: lifecycle,
      createManager: (_) => _MemoryMediaCache(),
      evictImageKey: (key) async => evicted.add(key),
    );
      final container = ProviderContainer(
        overrides: [
      accountStoreProvider.overrideWithValue(store),
      imageCacheProvider.overrideWithValue(images),
        ],
      );
    addTearDown(container.dispose);
    addTearDown(images.dispose);

    await container.read(currentAccountProvider.notifier).select(account);
    final imageKey = Object();
    images.forAccount(account.id);
    images.trackImageKey(account.id, imageKey);
    final epoch = container.read(accountStateEpochProvider);

    await expectLater(
      container.read(apiProvider).get('/protected'),
      throwsA(isA<ApiException>()),
    );
    await pumpEventQueue();

    expect(container.read(currentAccountProvider), isNull);
    expect(container.read(authExpiredProvider)?.id, account.id);
    expect(container.read(accountStateEpochProvider), epoch + 1);
    expect(evicted, [same(imageKey)]);
    expect((await store.load()).single.token, account.token);
  });

  test(
    'session expiry is visible before delayed current-id deletion',
    () async {
    final account = Account(
      serverUrl: 'https://delayed-expiry.example',
      token: 'delayed-expiry-token',
      userId: 'delayed-expiry-user',
      displayName: 'Delayed expiry',
    );
    final storage = _GatedCurrentIdStorage();
    final store = AccountStore(storage);
    await store.save([account]);
    final images = AccountImageCacheManager(
      createManager: (_) => _MemoryMediaCache(),
    );
      final container = ProviderContainer(
        overrides: [
      accountStoreProvider.overrideWithValue(store),
      imageCacheProvider.overrideWithValue(images),
        ],
      );
    addTearDown(container.dispose);
    addTearDown(() async {
      if (!storage.releaseDelete.isCompleted) {
        storage.releaseDelete.complete();
      }
      await images.dispose();
    });

    await container.read(currentAccountProvider.notifier).select(account);
    final expiry = container
        .read(currentAccountProvider.notifier)
        .expireIfCurrent(account);
    await storage.deleteStarted.future;

    expect(container.read(currentAccountProvider), isNull);
    expect(container.read(authExpiredProvider), same(account));

    storage.releaseDelete.complete();
    await expiry;
    expect(await storage.read('currentAccountId'), isNull);
    },
  );

  test('a late 401 from account A cannot log out account B', () async {
    final server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((request) {
      request.response.statusCode = 401;
      request.response.headers.contentType = ContentType.json;
      request.response.write('{"message":"expired A"}');
      request.response.close();
    });
    addTearDown(() => server.close());

    final accountA = Account(
      serverUrl: 'http://127.0.0.1:${server.port}',
      token: 'late-a-token',
      userId: 'a',
      displayName: 'A',
    );
    final accountB = Account(
      serverUrl: 'https://account-b.example',
      token: 'live-b-token',
      userId: 'b',
      displayName: 'B',
    );
    final store = AccountStore(FakeStorage());
    await store.save([accountA, accountB]);
    final container = ProviderContainer(
      overrides: [accountStoreProvider.overrideWithValue(store)],
    );
    addTearDown(container.dispose);

    await container.read(accountsProvider.future);
    await container.read(currentAccountProvider.notifier).select(accountA);
    final apiA = container.read(apiProvider);
    await container.read(currentAccountProvider.notifier).select(accountB);

    await expectLater(apiA.get('/protected'), throwsA(isA<ApiException>()));
    await pumpEventQueue();

    expect(container.read(currentAccountProvider), same(accountB));
    expect(container.read(authExpiredProvider), isNull);
  });

  test('a late 401 from an old token cannot expire its replacement', () async {
    final requestStarted = Completer<void>();
    final releaseResponse = Completer<void>();
    String? authorization;
    final server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((request) async {
      authorization = request.headers.value(HttpHeaders.authorizationHeader);
      requestStarted.complete();
      await releaseResponse.future;
      request.response.statusCode = 401;
      request.response.headers.contentType = ContentType.json;
      request.response.write('{"message":"expired old token"}');
      await request.response.close();
    });
    addTearDown(() => server.close());

    final oldAccount = Account(
      serverUrl: 'http://127.0.0.1:${server.port}',
      token: 'old-token',
      userId: 'same-user',
      displayName: 'Old session',
    );
    final replacement = Account(
      serverUrl: oldAccount.serverUrl,
      token: 'replacement-token',
      userId: oldAccount.userId,
      displayName: 'Replacement session',
    );
    final store = AccountStore(FakeStorage());
    await store.save([oldAccount]);
    final container = ProviderContainer(
      overrides: [accountStoreProvider.overrideWithValue(store)],
    );
    addTearDown(container.dispose);

    await container.read(accountsProvider.future);
    await container.read(currentAccountProvider.notifier).select(oldAccount);
    final oldApi = container.read(apiProvider);
    final lateRequest = oldApi.get('/protected');
    await requestStarted.future;
    expect(authorization, 'Bearer old-token');

    await container.read(accountsProvider.notifier).upsert(replacement);
    await container.read(currentAccountProvider.notifier).select(replacement);
    releaseResponse.complete();

    await expectLater(lateRequest, throwsA(isA<ApiException>()));
    await pumpEventQueue();
    expect(container.read(currentAccountProvider), same(replacement));
    expect(container.read(apiProvider).token, replacement.token);
    expect(container.read(authExpiredProvider), isNull);
  });

  test(
    'a stale 401 preserves a replacement through cold-outage reconciliation',
    () async {
      final oldAccount = Account(
        serverUrl: 'https://replacement-race.example',
        token: 'old-token',
        userId: 'same-user',
        displayName: 'Old session',
      );
      final replacement = Account(
        serverUrl: oldAccount.serverUrl,
        token: 'replacement-token',
        userId: oldAccount.userId,
        displayName: 'Replacement session',
      );
      final keyring = _UnavailableKeyring()
        ..data['accounts'] = jsonEncode([oldAccount.toJson()]);
      final files = FakeStorage()
        ..data['keyringHeld'] = 'true'
        ..data['accounts'] = jsonEncode([oldAccount.toJson()])
        ..data['fallback.accounts'] = 'merge';
      final store = AccountStore(
        LinuxKeyringStore(keyring: keyring, files: files),
      );
      final container = ProviderContainer(
        overrides: [accountStoreProvider.overrideWithValue(store)],
      );
      addTearDown(container.dispose);

      await container.read(accountsProvider.future);
      await container.read(currentAccountProvider.notifier).select(oldAccount);
      await container.read(accountsProvider.notifier).upsert(replacement);

      final expiry = container
          .read(currentAccountProvider.notifier)
          .expireIfCurrent(oldAccount);
      final signInSelection = container
          .read(currentAccountProvider.notifier)
          .select(replacement);
      await Future.wait([expiry, signInSelection]);

      expect(container.read(currentAccountProvider), same(replacement));
      expect((await store.load()).single.token, replacement.token);
      keyring.reachable = true;
      final restarted = AccountStore(
        LinuxKeyringStore(keyring: keyring, files: files),
      );
      expect((await restarted.load()).single.token, replacement.token);
    },
  );

  test('a delayed 401 cannot sign out a queued account switch', () async {
    final requestStarted = Completer<void>();
    final releaseResponse = Completer<void>();
    final server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((request) async {
      requestStarted.complete();
      await releaseResponse.future;
      request.response.statusCode = 401;
      request.response.headers.contentType = ContentType.json;
      request.response.write('{"message":"expired A"}');
      await request.response.close();
    });
    addTearDown(() => server.close());

    final accountA = Account(
      serverUrl: 'http://127.0.0.1:${server.port}',
      token: 'queued-a-token',
      userId: 'a',
      displayName: 'A',
    );
    final accountB = Account(
      serverUrl: 'https://queued-b.example',
      token: 'queued-b-token',
      userId: 'b',
      displayName: 'B',
    );
    final storage = FakeStorage();
    final store = AccountStore(storage);
    await store.save([accountA, accountB]);
    final evictionStarted = Completer<void>();
    final releaseEviction = Completer<void>();
    final imageA = Object();
    final images = AccountImageCacheManager(
      createManager: (_) => _MemoryMediaCache(),
      evictImageKey: (key) async {
        if (identical(key, imageA) && !evictionStarted.isCompleted) {
          evictionStarted.complete();
          await releaseEviction.future;
        }
      },
    );
    final container = ProviderContainer(
      overrides: [
      accountStoreProvider.overrideWithValue(store),
      imageCacheProvider.overrideWithValue(images),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(() async {
      if (!releaseResponse.isCompleted) releaseResponse.complete();
      if (!releaseEviction.isCompleted) releaseEviction.complete();
      await images.dispose();
    });

    await container.read(accountsProvider.future);
    await container.read(currentAccountProvider.notifier).select(accountA);
    images.forAccount(accountA.id);
    images.trackImageKey(accountA.id, imageA);
    final oldRequest = container.read(apiProvider).get('/protected');
    await requestStarted.future;

    final toB = container
        .read(currentAccountProvider.notifier)
        .select(accountB);
    await evictionStarted.future;
    releaseResponse.complete();
    await expectLater(oldRequest, throwsA(isA<ApiException>()));
    await pumpEventQueue();

    expect(container.read(currentAccountProvider), same(accountA));
    expect(await storage.read('currentAccountId'), accountA.id);
    expect(container.read(authExpiredProvider), isNull);

    releaseEviction.complete();
    await toB;
    await pumpEventQueue();
    expect(container.read(currentAccountProvider), same(accountB));
    expect(await storage.read('currentAccountId'), accountB.id);
    expect(container.read(authExpiredProvider), isNull);
  });

  test(
    'replacement account stays selected while target revocation waits',
      () async {
    final server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((request) async {
        final isAccountB =
            request.headers.value(HttpHeaders.authorizationHeader) ==
          'Bearer remove-b-token';
      request.response.headers.contentType = ContentType.json;
      if (request.uri.path == '/api/projects') {
          request.response.write(
            jsonEncode({
          'items': [
            {
              'id': isAccountB ? 'project-b' : 'project-a',
              'name': isAccountB ? 'Project B' : 'Project A',
            },
          ],
            }),
          );
      } else if (request.uri.path == '/api/users') {
          request.response.write(
            jsonEncode({
          'items': [
            {
              'id': isAccountB ? 'user-b' : 'user-a',
              'name': isAccountB ? 'User B' : 'User A',
              'role': 'admin',
            },
          ],
            }),
          );
      } else {
        request.response.statusCode = 404;
        request.response.write('{"message":"not found"}');
      }
      await request.response.close();
    });
    addTearDown(() => server.close());
    final serverUrl = 'http://127.0.0.1:${server.port}';
    final accountA = Account(
      serverUrl: serverUrl,
      token: 'remove-a-token',
      userId: 'a',
      displayName: 'A',
    );
    final accountB = Account(
      serverUrl: serverUrl,
      token: 'remove-b-token',
      userId: 'b',
      displayName: 'B',
    );
    final store = AccountStore(FakeStorage());
    await store.save([accountA, accountB]);
    final lifecycle = _PauseAfterRemovalLifecycle();
      final cacheDirectory = await Directory.systemTemp.createTemp(
        'account_removal_switch',
      );
    final envelopes = EnvelopeCache(
      directory: cacheDirectory,
      lifecycle: lifecycle,
    );
    final evictedImages = <Object>[];
    final images = AccountImageCacheManager(
      lifecycle: lifecycle,
      createManager: (_) => _MemoryMediaCache(),
      evictImageKey: (key) async => evictedImages.add(key),
    );
    final sockets = <_RecordingSocket>[];
    final gateApi = _GatedLogoutApi(accountA.serverUrl, accountA.token);
    final container = ProviderContainer(
      overrides: [
        accountStoreProvider.overrideWithValue(store),
        cacheLifecycleProvider.overrideWithValue(lifecycle),
        envelopeCacheProvider.overrideWithValue(envelopes),
        imageCacheProvider.overrideWithValue(images),
        accountApiFactoryProvider.overrideWithValue((_) => gateApi),
        userSocketFactoryProvider.overrideWithValue((serverUrl, token) {
          final socket = _RecordingSocket(serverUrl, token);
          sockets.add(socket);
          return socket;
        }),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(() async {
      await images.dispose();
      await cacheDirectory.delete(recursive: true);
    });
      final projectsSubscription = container.listen(
        projectsProvider,
        (_, _) {},
      );
      final usersSubscription = container.listen(allUsersProvider, (_, _) {});
    addTearDown(projectsSubscription.close);
    addTearDown(usersSubscription.close);

    await container.read(accountsProvider.future);
    await container.read(currentAccountProvider.notifier).select(accountA);
    await container.read(projectsProvider.future);
    await container.read(allUsersProvider.future);
    final socketA = container.read(userSocketProvider)! as _RecordingSocket;
    final imageA = Object();
    images.forAccount(accountA.id);
    images.trackImageKey(accountA.id, imageA);
    final imageCacheB = images.forAccount(accountB.id);
    final removal = container.read(accountRemovalProvider).remove(accountA);
    await Future.wait([
      gateApi.started.future,
      lifecycle.reachedBarrier.future,
    ]);

    expect(container.read(currentAccountProvider), same(accountA));
      expect(() => container.read(apiProvider), throwsA(isA<Exception>()));
    await container.read(currentAccountProvider.notifier).select(accountB);
    expect(container.read(currentAccountProvider), same(accountB));
    final apiB = container.read(apiProvider);
    final socketB = container.read(userSocketProvider)! as _RecordingSocket;
    await container.read(projectsProvider.future);
    await container.read(allUsersProvider.future);

    lifecycle.releaseBarrier.complete();
    gateApi.release.complete();
      expect((await removal).status, AccountRemovalStatus.removed);
    expect(container.read(currentAccountProvider), same(accountB));
    expect((await store.load()).map((account) => account.id), [accountB.id]);
    expect(container.read(apiProvider), same(apiB));
    expect(apiB.serverUrl, accountB.serverUrl);
    expect(apiB.token, accountB.token);
    expect(
      container.read(projectsProvider).value?.projects.single.name,
      'Project B',
    );
      expect(container.read(allUsersProvider).value?.single.name, 'User B');
    expect(await envelopes.get('${accountB.id}-projects'), isNotNull);
    expect(images.forAccount(accountB.id), same(imageCacheB));
    expect(socketA.disposed, isTrue);
    expect(container.read(userSocketProvider), same(socketB));
    expect(socketB.disposed, isFalse);
    expect(socketB.serverUrl, accountB.serverUrl);
    expect(socketB.token, accountB.token);
    expect(evictedImages, [same(imageA)]);
    },
  );

  test(
    'removal cannot sign out a replacement queued behind eviction',
    () async {
    final accountA = Account(
      serverUrl: 'https://queued-removal-a.example',
      token: 'queued-removal-a-token',
      userId: 'a',
      displayName: 'A',
    );
    final accountB = Account(
      serverUrl: 'https://queued-removal-b.example',
      token: 'queued-removal-b-token',
      userId: 'b',
      displayName: 'B',
    );
    final storage = FakeStorage();
    final store = AccountStore(storage);
    await store.save([accountA, accountB]);
    final lifecycle = _PauseAfterRemovalLifecycle();
    final gateApi = _GatedLogoutApi(accountA.serverUrl, accountA.token);
    final evictionStarted = Completer<void>();
    final releaseEviction = Completer<void>();
    final imageA = Object();
    final images = _GatedImageCache(
      lifecycle: lifecycle,
      evictImageKey: (key) async {
        if (identical(key, imageA) && !evictionStarted.isCompleted) {
          evictionStarted.complete();
          await releaseEviction.future;
        }
      },
    );
      final container = ProviderContainer(
        overrides: [
      accountStoreProvider.overrideWithValue(store),
      cacheLifecycleProvider.overrideWithValue(lifecycle),
      envelopeCacheProvider.overrideWithValue(_RecordingEnvelopeCache()),
      imageCacheProvider.overrideWithValue(images),
      accountApiFactoryProvider.overrideWithValue((_) => gateApi),
        ],
      );
    addTearDown(container.dispose);
    addTearDown(() async {
      if (!gateApi.release.isCompleted) gateApi.release.complete();
      if (!lifecycle.releaseBarrier.isCompleted) {
        lifecycle.releaseBarrier.complete();
      }
      if (!releaseEviction.isCompleted) releaseEviction.complete();
      await images.dispose();
    });

    await container.read(accountsProvider.future);
    await container.read(currentAccountProvider.notifier).select(accountA);
    images.forAccount(accountA.id);
    images.trackImageKey(accountA.id, imageA);
    final removal = container.read(accountRemovalProvider).remove(accountA);
    await Future.wait([
      lifecycle.reachedBarrier.future,
      gateApi.started.future,
    ]);

    final toB = container
        .read(currentAccountProvider.notifier)
        .select(accountB);
    await evictionStarted.future;
    lifecycle.releaseBarrier.complete();
    await pumpEventQueue();
    expect(container.read(currentAccountProvider), same(accountA));
    expect(await storage.read('currentAccountId'), accountA.id);

    gateApi.release.complete();
    releaseEviction.complete();
    await toB;
    final result = await removal;
    expect(result.status, AccountRemovalStatus.removed);
    expect(container.read(currentAccountProvider), same(accountB));
    expect(await storage.read('currentAccountId'), accountB.id);
    expect((await store.load()).map((account) => account.id), [accountB.id]);
    },
  );

  test('Account json round-trip', () {
    final a = Account(
      serverUrl: 'https://p.example.com',
      token: 'jwt',
      userId: 'u1',
      displayName: 'Demo',
    );
    expect(a.id, 'https://p.example.com#u1');
    final b = Account.fromJson(
      jsonDecode(jsonEncode(a.toJson())) as Map<String, dynamic>,
    );
    expect(b.id, a.id);
    expect(b.token, 'jwt');
    expect(b.displayName, 'Demo');
  });

  test('AccountStore save/load', () async {
    final store = AccountStore(FakeStorage());
    final a = Account(
      serverUrl: 'https://x',
      token: 't',
      userId: 'u',
      displayName: 'D',
    );
    await store.save([a]);
    final loaded = await store.load();
    expect(loaded, hasLength(1));
    expect(loaded.single.id, a.id);
  });

  test('AccountStore load empty', () async {
    expect(await AccountStore(FakeStorage()).load(), isEmpty);
  });

  test('AccountStore logs corrupt JSON offsets without source text', () async {
    final storage = FakeStorage()..data['accounts'] = '["raw-account-token"x';
    final logged = <String>[];
    final previous = debugPrint;
    debugPrint = (message, {wrapWidth}) => logged.add(message ?? '');
    addTearDown(() => debugPrint = previous);

    await expectLater(
      AccountStore(storage).load(),
      throwsA(isA<CorruptProfileStateException>()),
    );

    final output = logged.join('\n');
    expect(output, contains('FormatException at offset'));
    expect(output, isNot(contains('raw-account-token')));
  });

  test(
    'pending current id rollback is recovered before a failed merge probe',
    () async {
      final accountA = Account(
        serverUrl: 'https://rollback-probe.example',
        token: 'rollback-a-token',
        userId: 'a',
        displayName: 'A',
      );
      final accountB = Account(
        serverUrl: accountA.serverUrl,
        token: 'rollback-b-token',
        userId: 'b',
        displayName: 'B',
      );
      final keyring = FakeStorage()
        ..data['accounts'] = jsonEncode([accountA.toJson(), accountB.toJson()])
        ..data['currentAccountId'] = accountA.id;
      final files = _FailOnceStagedAccountsReadStorage()
        ..data['keyringHeld'] = 'true'
        ..data['accounts'] = jsonEncode([accountA.toJson(), accountB.toJson()])
        ..data['fallback.accounts'] = 'merge'
        ..data['staged.accounts'] = 'true'
        ..data['currentAccountId'] = accountB.id
        ..data['fallback.currentAccountId'] = 'merge'
        ..data['rollback.currentAccountId'] = jsonEncode({
          'file': accountA.id,
          'marker': 'merge',
          'state': 'pending',
        });
      final store = AccountStore(
        LinuxKeyringStore(keyring: keyring, files: files),
      );
      final container = ProviderContainer(
        overrides: [accountStoreProvider.overrideWithValue(store)],
      );
      addTearDown(container.dispose);

      await container.read(currentAccountProvider.notifier).restore();

      expect(container.read(currentAccountProvider)?.id, accountA.id);
      expect(files.data['currentAccountId'], accountA.id);
      expect(files.data, isNot(contains('rollback.currentAccountId')));
    },
  );

  test(
    'a transient removal-state read failure still restores the saved account',
    () async {
      final accountA = Account(
        serverUrl: 'https://removal-read-retry.example',
        token: 'removal-read-a-token',
        userId: 'a',
        displayName: 'A',
      );
      final keyring = _FailOnceRemovalReadKeyring();
      final files = FakeStorage()
        ..data['accounts'] = jsonEncode([accountA.toJson()])
        ..data['currentAccountId'] = accountA.id;
      final store = AccountStore(
        LinuxKeyringStore(keyring: keyring, files: files),
      );
      final container = ProviderContainer(
        overrides: [accountStoreProvider.overrideWithValue(store)],
      );
      addTearDown(container.dispose);

      await container.read(currentAccountProvider.notifier).restore();

      expect(keyring.failRemovalRead, isFalse);
      expect(container.read(currentAccountProvider)?.id, accountA.id);
      expect(container.read(signInBlockedProvider), isFalse);
    },
  );

  test(
    'a failed expired current-id delete reports selection failure separately',
    () async {
      final logged = <String>[];
      final previousDebugPrint = debugPrint;
      debugPrint = (message, {wrapWidth}) => logged.add(message ?? '');
      addTearDown(() => debugPrint = previousDebugPrint);

      final server = await HttpServer.bind('127.0.0.1', 0);
      server.listen((request) {
        request.response.statusCode = 401;
        request.response.headers.contentType = ContentType.json;
        request.response.write('{"message":"expired C"}');
        request.response.close();
      });
      addTearDown(() => server.close());

      final accountA = Account(
        serverUrl: 'https://keyring-account.example',
        token: 'keyring-a-token',
        userId: 'a',
        displayName: 'A',
      );
      final accountC = Account(
        serverUrl: 'http://127.0.0.1:${server.port}',
        token: 'cold-outage-c-token',
        userId: 'c',
        displayName: 'C',
      );
      final keyring = _UnavailableKeyring()
        ..data['accounts'] = jsonEncode([accountA.toJson()])
        ..data['currentAccountId'] = accountA.id;
      final files = _FailOnceDeleteStorage()..data['keyringHeld'] = 'true';
      final store = AccountStore(
        LinuxKeyringStore(keyring: keyring, files: files),
      );
      final container = ProviderContainer(
        overrides: [accountStoreProvider.overrideWithValue(store)],
      );
      addTearDown(container.dispose);

      await container.read(currentAccountProvider.notifier).restore();
      expect(container.read(currentAccountProvider), isNull);
      await container.read(accountsProvider.future);
      await container.read(accountsProvider.notifier).upsert(accountC);
      await container.read(currentAccountProvider.notifier).select(accountC);
      files.failDeleteKey = 'currentAccountId';

      await expectLater(
        container.read(apiProvider).get('/protected'),
        throwsA(isA<ApiException>()),
      );
      await files.failedDelete.future;
      await pumpEventQueue();

      expect(container.read(currentAccountProvider), isNull);
      expect(container.read(authExpiredProvider)?.id, accountC.id);
      expect(jsonDecode(files.data['accounts']!) as List, isEmpty);
      expect(files.data['currentAccountId'], accountC.id);
      expect(
        container.read(keyringFallbackNoticeProvider),
        contains(KeyringFallbackNotice.expiredAccountSelectionFailed),
      );
      expect(
        container.read(keyringFallbackNoticeProvider),
        isNot(contains(KeyringFallbackNotice.expiredAccountPruningFailed)),
      );
      expect(
        logged.join('\n'),
        contains(
          'CurrentAccountNotifier expired-account selection failed: '
          'FileSystemException',
        ),
      );
      expect(
        logged.join('\n'),
        isNot(
          contains('CurrentAccountNotifier expired-account pruning failed'),
        ),
      );

      keyring.reachable = true;
      final restartedStore = AccountStore(
        LinuxKeyringStore(keyring: keyring, files: files),
      );
      final restarted = ProviderContainer(
        overrides: [accountStoreProvider.overrideWithValue(restartedStore)],
      );
      addTearDown(restarted.dispose);

      await restarted.read(currentAccountProvider.notifier).restore();

      expect(restarted.read(currentAccountProvider), isNull);
      expect((await restartedStore.load()).map((account) => account.id), [
        accountA.id,
      ]);
      expect(keyring.data['currentAccountId'], accountC.id);
    },
  );

  test(
    'corrupt keyring removal state blocks sign-in from replacing saved accounts',
    () async {
      final savedA = Account(
        serverUrl: 'https://corrupt-removal.example',
        token: 'saved-a-token',
        userId: 'saved-a',
        displayName: 'Saved A',
      );
      final savedB = Account(
        serverUrl: 'https://corrupt-removal.example',
        token: 'saved-b-token',
        userId: 'saved-b',
        displayName: 'Saved B',
      );
      final keyring = FakeStorage()
        ..data['accounts'] = jsonEncode([savedA.toJson(), savedB.toJson()])
        ..data['accountRemovalFailures'] = '{corrupt-removal-state'
        ..data['currentAccountId'] = savedA.id;
      final files = FakeStorage()..data['keyringHeld'] = 'true';
      final signedIn = Account(
        serverUrl: savedA.serverUrl,
        token: 'new-token',
        userId: 'new-user',
        displayName: 'New',
      );

      AccountStore newStore() =>
          AccountStore(LinuxKeyringStore(keyring: keyring, files: files));

      final firstStore = newStore();
      final first = ProviderContainer(
        overrides: [accountStoreProvider.overrideWithValue(firstStore)],
      );
      addTearDown(first.dispose);

      await first.read(currentAccountProvider.notifier).restore();
      expect(first.read(currentAccountProvider), isNull);
      expect(await first.read(accountsProvider.future), isEmpty);
      await expectLater(
        first.read(accountsProvider.notifier).upsert(signedIn),
        throwsA(isA<CorruptProfileStateException>()),
      );
      expect((await firstStore.load()).map((account) => account.token), [
        'saved-a-token',
        'saved-b-token',
      ]);
      expect(
        first.read(keyringFallbackNoticeProvider),
        contains(KeyringFallbackNotice.signInBlocked),
      );

      final restartedStore = newStore();
      final restarted = ProviderContainer(
        overrides: [accountStoreProvider.overrideWithValue(restartedStore)],
      );
      addTearDown(restarted.dispose);
      await restarted.read(currentAccountProvider.notifier).restore();
      expect(restarted.read(currentAccountProvider), isNull);
      expect((await restartedStore.load()).map((account) => account.token), [
        'saved-a-token',
        'saved-b-token',
      ]);
    },
  );

  test('corrupt account-list reads show sign-in recovery', () async {
    const malformedAccounts = '{not-json';
    final storage = FakeStorage()..data['accounts'] = malformedAccounts;
    final store = AccountStore(storage);
    final container = ProviderContainer(
      overrides: [accountStoreProvider.overrideWithValue(store)],
    );
    addTearDown(container.dispose);
    final signedIn = Account(
      serverUrl: 'https://corrupt-accounts.example',
      token: 'new-token',
      userId: 'new-user',
      displayName: 'New',
    );

    await expectLater(
      store.load(),
      throwsA(isA<CorruptProfileStateException>()),
    );
    expect(await container.read(accountsProvider.future), isEmpty);
    expect(
      container.read(keyringFallbackNoticeProvider),
      contains(KeyringFallbackNotice.corruptProfileData),
    );
    await container.read(accountsProvider.notifier).upsert(signedIn);
    expect(storage.data['accounts'], contains('new-token'));
    expect(storage.data['accounts.corruptRecovery'], malformedAccounts);
    expect(storage.writes, contains('accounts.corruptRecovery'));
    expect(
      storage.writes.indexOf('accounts.corruptRecovery'),
      lessThan(storage.writes.indexOf('accounts')),
    );
    expect(
      container.read(keyringFallbackNoticeProvider),
      contains(KeyringFallbackNotice.corruptProfileData),
    );

    final malformedEntry = FakeStorage()..data['accounts'] = '[42]';
    await expectLater(
      AccountStore(malformedEntry).load(),
      throwsA(isA<CorruptProfileStateException>()),
    );
  });

  test(
    'corrupt account data is not replaced when its recovery copy fails',
    () async {
      const malformedAccounts = '{not-json';
      final storage = _FailingStorage()
        ..data['accounts'] = malformedAccounts
        ..failWriteKey = 'accounts.corruptRecovery';
      final store = AccountStore(storage);
      final container = ProviderContainer(
        overrides: [accountStoreProvider.overrideWithValue(store)],
      );
      addTearDown(container.dispose);
      final signedIn = Account(
        serverUrl: 'https://corrupt-accounts.example',
        token: 'new-token',
        userId: 'new-user',
        displayName: 'New',
      );

      await expectLater(
        container.read(accountsProvider.future),
        throwsStateError,
      );
      await expectLater(
        container.read(accountsProvider.notifier).upsert(signedIn),
        throwsStateError,
      );
      expect(storage.data['accounts'], malformedAccounts);
      expect(storage.writes, isNot(contains('accounts')));
    },
  );

  test('failed removal-intent persistence leaves the account open', () async {
    final storage = _FailingStorage();
    final store = AccountStore(storage);
    final account = Account(
      serverUrl: 'https://intent-failure.example',
      token: 'intent-failure-token',
      userId: 'u1',
      displayName: 'Intent failure',
    );
    await store.save([account]);
    final lifecycle = AccountCacheLifecycle();
    final envelopes = _RecordingEnvelopeCache();
    final images = _RecordingImageCache(lifecycle: lifecycle);
    final container = ProviderContainer(
      overrides: [
        accountStoreProvider.overrideWithValue(store),
        envelopeCacheProvider.overrideWithValue(envelopes),
        imageCacheProvider.overrideWithValue(images),
        cacheLifecycleProvider.overrideWithValue(lifecycle),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(images.dispose);

    await container.read(accountsProvider.future);
    storage.failNextWrite = true;
    await expectLater(
      container.read(accountsProvider.notifier).remove(account.id),
      throwsA(isA<CachePurgeException>()),
    );

    expect(envelopes.purgedAccountIds, isEmpty);
    expect(images.purgedAccountIds, isEmpty);
    expect((await store.load()).single.id, account.id);
    expect(await store.loadRemovalFailures(), isEmpty);
    expect(images.forAccount(account.id), isNotNull);
  });

  test(
    'expiry and removal both finish when expiry starts during intent persistence',
    () async {
      final storage = _GatedRemovalIntentStorage();
      final store = AccountStore(storage);
      final account = Account(
        serverUrl: 'https://removal-expiry-race.example',
        token: 'removal-expiry-token',
        userId: 'u1',
        displayName: 'Removal expiry race',
      );
      await store.save([account]);
      final lifecycle = AccountCacheLifecycle();
      final images = _RecordingImageCache(lifecycle: lifecycle);
      final container = ProviderContainer(
        overrides: [
          accountStoreProvider.overrideWithValue(store),
          cacheLifecycleProvider.overrideWithValue(lifecycle),
          envelopeCacheProvider.overrideWithValue(_RecordingEnvelopeCache()),
          imageCacheProvider.overrideWithValue(images),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(images.dispose);
      addTearDown(() {
        if (!storage.releaseRemovalIntentWrite.isCompleted) {
          storage.releaseRemovalIntentWrite.complete();
        }
      });

      await container.read(accountsProvider.future);
      await container.read(currentAccountProvider.notifier).select(account);
      final removal = container.read(accountsProvider.notifier).remove(account.id);
      await storage.removalIntentWriteStarted.future;
      final expiry = container
          .read(currentAccountProvider.notifier)
          .expireIfCurrent(account);
      await pumpEventQueue();

      storage.releaseRemovalIntentWrite.complete();
      await Future.wait<void>([removal, expiry]).timeout(
        const Duration(seconds: 3),
      );

      expect(container.read(currentAccountProvider), isNull);
      expect(await store.load(), isEmpty);
    },
  );

  test(
    'durable removal intent closes a reconstructed lifecycle before purge',
    () async {
      final storage = FakeStorage();
      final store = AccountStore(storage);
      final accountA = Account(
        serverUrl: 'https://intent-restart.example',
        token: 'intent-restart-a-token',
        userId: 'a',
        displayName: 'A',
      );
      final accountB = Account(
        serverUrl: 'https://intent-restart.example',
        token: 'intent-restart-b-token',
        userId: 'b',
        displayName: 'B',
      );
      await store.save([accountA, accountB]);

      final lifecycle = _PauseAfterRemovalLifecycle();
      final firstEnvelopes = _RecordingEnvelopeCache(shouldFail: true);
      final firstImages = _RecordingImageCache(lifecycle: lifecycle);
      final firstContainer = ProviderContainer(
        overrides: [
          accountStoreProvider.overrideWithValue(store),
          envelopeCacheProvider.overrideWithValue(firstEnvelopes),
          imageCacheProvider.overrideWithValue(firstImages),
          cacheLifecycleProvider.overrideWithValue(lifecycle),
        ],
      );
      addTearDown(firstContainer.dispose);
      addTearDown(firstImages.dispose);
      await firstContainer.read(accountsProvider.future);

      final removal = firstContainer
          .read(accountsProvider.notifier)
          .remove(accountA.id);
      await lifecycle.reachedBarrier.future;
      expect(await store.loadRemovalFailures(), contains(accountA.id));

      final reconstructedLifecycle = AccountCacheLifecycle();
      final reconstructedImages = _RecordingImageCache(
        lifecycle: reconstructedLifecycle,
      );
      final reconstructedContainer = ProviderContainer(
        overrides: [
          accountStoreProvider.overrideWithValue(store),
          envelopeCacheProvider.overrideWithValue(_RecordingEnvelopeCache()),
          imageCacheProvider.overrideWithValue(reconstructedImages),
          cacheLifecycleProvider.overrideWithValue(reconstructedLifecycle),
        ],
      );
      addTearDown(reconstructedContainer.dispose);
      addTearDown(reconstructedImages.dispose);
      await reconstructedContainer.read(accountsProvider.future);
      expect(
        () => reconstructedImages.forAccount(accountA.id),
        throwsA(isA<AccountCacheClosedException>()),
      );
      expect(reconstructedImages.forAccount(accountB.id), isNotNull);

      lifecycle.releaseBarrier.complete();
      await expectLater(removal, throwsA(isA<CachePurgeException>()));
    },
  );

  test(
    'concurrent removal-intent updates retain both account tombstones',
    () async {
      final storage = _DelayedStorage();
      final store = AccountStore(storage);

      final first = store.markRemovalFailed('https://concurrent.example#a');
      final second = store.markRemovalFailed('https://concurrent.example#b');
      await Future.wait([first, second]);

      expect(await store.loadRemovalFailures(), {
        'https://concurrent.example#a',
        'https://concurrent.example#b',
      });
    },
  );

  test('concurrent failed removals retain both accounts closed', () async {
    final storage = _DelayedStorage();
    final store = AccountStore(storage);
    final accountA = Account(
      serverUrl: 'https://concurrent-removal.example',
      token: 'concurrent-removal-a-token',
      userId: 'a',
      displayName: 'A',
    );
    final accountB = Account(
      serverUrl: 'https://concurrent-removal.example',
      token: 'concurrent-removal-b-token',
      userId: 'b',
      displayName: 'B',
    );
    await store.save([accountA, accountB]);
    final lifecycle = AccountCacheLifecycle();
    final envelopes = _RecordingEnvelopeCache(failuresRemaining: 2);
    final images = _RecordingImageCache(
      failuresRemaining: 2,
      lifecycle: lifecycle,
    );
    final container = ProviderContainer(
      overrides: [
        accountStoreProvider.overrideWithValue(store),
        envelopeCacheProvider.overrideWithValue(envelopes),
        imageCacheProvider.overrideWithValue(images),
        cacheLifecycleProvider.overrideWithValue(lifecycle),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(images.dispose);
    await container.read(accountsProvider.future);

    Future<void> expectFailure(Future<void> removal) async {
      await expectLater(removal, throwsA(isA<CachePurgeException>()));
    }

    final notifier = container.read(accountsProvider.notifier);
    await Future.wait([
      expectFailure(notifier.remove(accountA.id)),
      expectFailure(notifier.remove(accountB.id)),
    ]);

    expect(await store.loadRemovalFailures(), {accountA.id, accountB.id});
    expect((await store.load()).map((account) => account.id), {
      accountA.id,
      accountB.id,
    });
    expect(envelopes.purgedAccountIds, containsAll([accountA.id, accountB.id]));
    expect(images.purgedAccountIds, containsAll([accountA.id, accountB.id]));
    expect(
      () => images.forAccount(accountA.id),
      throwsA(isA<AccountCacheClosedException>()),
    );
    expect(
      () => images.forAccount(accountB.id),
      throwsA(isA<AccountCacheClosedException>()),
    );
  });

  test(
    'concurrent successful removals cannot resurrect either account',
    () async {
      final storage = _ConcurrentAccountStorage();
      final store = AccountStore(storage);
      final accountA = Account(
        serverUrl: 'https://concurrent-success.example',
        token: 'concurrent-success-a-token',
        userId: 'a',
        displayName: 'A',
      );
      final accountB = Account(
        serverUrl: 'https://concurrent-success.example',
        token: 'concurrent-success-b-token',
        userId: 'b',
        displayName: 'B',
      );
      await store.save([accountA, accountB]);
      storage.coordinateAccountWrites = true;

      final lifecycle = AccountCacheLifecycle();
      final container = ProviderContainer(
        overrides: [
          accountStoreProvider.overrideWithValue(store),
          envelopeCacheProvider.overrideWithValue(_RecordingEnvelopeCache()),
          imageCacheProvider.overrideWithValue(
            _RecordingImageCache(lifecycle: lifecycle),
          ),
          cacheLifecycleProvider.overrideWithValue(lifecycle),
        ],
      );
      addTearDown(container.dispose);

      await container.read(accountsProvider.future);
      final notifier = container.read(accountsProvider.notifier);
      final first = notifier.remove(accountA.id);
      await storage.firstWriteStarted.future;
      final second = notifier.remove(accountB.id);

      var writesRaced = true;
      try {
        await storage.secondWriteStarted.future.timeout(
          const Duration(milliseconds: 100),
        );
      } on TimeoutException {
        writesRaced = false;
      }

      if (writesRaced) {
        // Without serialized account mutations, both removals save snapshots
        // based on [accountA, accountB]. Let the second write land first so the
        // first stale snapshot deterministically resurrects one account.
        storage.allowSecondWrite.complete();
        storage.allowFirstWrite.complete();
      } else {
        // A serialized implementation has only the first snapshot in flight.
        // Release it, then let the second removal observe the updated list.
        storage.allowFirstWrite.complete();
        await first;
        await storage.secondWriteStarted.future;
        storage.allowSecondWrite.complete();
      }

      await Future.wait([first, second]);
      expect(await store.load(), isEmpty);
    },
  );

  for (final record in ['missing', 'corrupt']) {
    test(
      '$record account records still restore durable removal closure before registration',
      () async {
        const accountId = 'https://missing-record.example#user';
        final storage = FakeStorage();
        storage.data['accountRemovalFailures'] = jsonEncode([accountId]);
        if (record == 'corrupt') storage.data['accounts'] = '{not-json';
        final store = AccountStore(storage);
        final lifecycle = AccountCacheLifecycle();
        final container = ProviderContainer(
          overrides: [
            accountStoreProvider.overrideWithValue(store),
            cacheLifecycleProvider.overrideWithValue(lifecycle),
          ],
        );
        final images = AccountImageCacheManager(
          lifecycle: lifecycle,
          createManager: (_) => _MemoryMediaCache(),
        );
        addTearDown(container.dispose);
        addTearDown(images.dispose);

        expect(await container.read(accountsProvider.future), isEmpty);
        expect(
          () => images.forAccount(accountId),
          throwsA(isA<AccountCacheClosedException>()),
        );
      },
    );
  }

  test('removing an account purges both caches before deleting it', () async {
    final storage = FakeStorage();
    final store = AccountStore(storage);
    final account = Account(
      serverUrl: 'https://p.example.com',
      token: 'secret-access-token',
      userId: 'u1',
      displayName: 'Demo',
    );
    await store.save([account]);
    final envelopes = _RecordingEnvelopeCache();
    final images = _RecordingImageCache();
    final container = ProviderContainer(
      overrides: [
        accountStoreProvider.overrideWithValue(store),
        envelopeCacheProvider.overrideWithValue(envelopes),
        imageCacheProvider.overrideWithValue(images),
      ],
    );
    addTearDown(container.dispose);

    await container.read(accountsProvider.future);
    await container.read(accountsProvider.notifier).remove(account.id);

    expect(envelopes.purgedAccountIds, [account.id]);
    expect(images.purgedAccountIds, [account.id]);
    expect(await store.load(), isEmpty);
  });

  test(
    'removal reports purge failure without leaking the token or deleting the account',
    () async {
      final storage = FakeStorage();
      final store = AccountStore(storage);
      final account = Account(
        serverUrl: 'https://p.example.com',
        token: 'secret-access-token',
        userId: 'u1',
        displayName: 'Demo',
      );
      await store.save([account]);
      final envelopes = _RecordingEnvelopeCache(shouldFail: true);
      final images = _RecordingImageCache();
      final container = ProviderContainer(
        overrides: [
          accountStoreProvider.overrideWithValue(store),
          envelopeCacheProvider.overrideWithValue(envelopes),
          imageCacheProvider.overrideWithValue(images),
        ],
      );
      addTearDown(container.dispose);

      await container.read(accountsProvider.future);
      Object? error;
      try {
        await container.read(accountsProvider.notifier).remove(account.id);
        fail('expected account removal to fail');
      } catch (e) {
        error = e;
      }

      expect(error, isA<CachePurgeException>());
      expect('$error', isNot(contains(account.token)));
      expect(
        (error as CachePurgeException).cause.message,
        isNot(contains(account.token)),
      );
      expect(envelopes.purgedAccountIds, [account.id]);
      expect(images.purgedAccountIds, [account.id]);
      expect((await store.load()).single.id, account.id);
    },
  );

  test(
    'removal keeps the barrier failure when envelope purge and marker retry fail',
    () async {
      final storage = _FailSecondRemovalMarkerWriteStorage();
      final store = AccountStore(storage);
      final account = Account(
        serverUrl: 'https://barrier-failure.example',
        token: 'barrier-token',
        userId: 'u1',
        displayName: 'Barrier failure',
      );
      await store.save([account]);
      final lifecycle = _FailingRemovalLifecycle();
      final envelopes = _RecordingEnvelopeCache(shouldFail: true);
      final images = _RecordingImageCache(lifecycle: lifecycle);
      final container = ProviderContainer(
        overrides: [
          accountStoreProvider.overrideWithValue(store),
          envelopeCacheProvider.overrideWithValue(envelopes),
          imageCacheProvider.overrideWithValue(images),
          cacheLifecycleProvider.overrideWithValue(lifecycle),
        ],
      );
      final logged = <String>[];
      final previousDebugPrint = debugPrint;
      debugPrint = (message, {wrapWidth}) => logged.add(message ?? '');
      addTearDown(() => debugPrint = previousDebugPrint);
      addTearDown(container.dispose);
      addTearDown(images.dispose);

      await container.read(accountsProvider.future);
      Object? error;
      try {
        await container.read(accountsProvider.notifier).remove(account.id);
        fail('expected account removal to fail');
      } catch (caught) {
        error = caught;
      }

      expect(error, isA<CachePurgeException>());
      expect(
        (error as CachePurgeException).cause.message,
        contains('removal barrier failed'),
      );
      expect(
        logged.join('\n'),
        contains(
          'CurrentAccountNotifier account removal marker retry failed: StateError',
        ),
      );
      expect(logged.join('\n'), isNot(contains('private marker retry detail')));
      expect((await store.load()).single.id, account.id);
      expect(await store.loadRemovalFailures(), contains(account.id));
    },
  );

  test(
    'removal keeps its first persistence failure and logs rollback failures',
    () async {
      final storage = _FailingRemovalRollbackStorage();
      final store = AccountStore(storage);
      final account = Account(
        serverUrl: 'https://rollback-failure.example',
        token: 'rollback-token',
        userId: 'u1',
        displayName: 'Rollback failure',
      );
      await store.save([account]);
      final envelopes = _RecordingEnvelopeCache();
      final images = _RecordingImageCache();
      final container = ProviderContainer(
        overrides: [
          accountStoreProvider.overrideWithValue(store),
          envelopeCacheProvider.overrideWithValue(envelopes),
          imageCacheProvider.overrideWithValue(images),
        ],
      );
      final logged = <String>[];
      final previousDebugPrint = debugPrint;
      debugPrint = (message, {wrapWidth}) => logged.add(message ?? '');
      addTearDown(() => debugPrint = previousDebugPrint);
      addTearDown(container.dispose);
      addTearDown(images.dispose);

      await container.read(accountsProvider.future);
      Object? error;
      try {
        await container.read(accountsProvider.notifier).remove(account.id);
        fail('expected account removal to fail');
      } catch (caught) {
        error = caught;
      }

      expect(error, isA<CachePurgeException>());
      expect(
        (error as CachePurgeException).cause.message,
        contains('primary removal marker clear failed'),
      );
      final output = logged.join('\n');
      expect(
        output,
        contains(
          'CurrentAccountNotifier account removal marker restore failed: StateError',
        ),
      );
      expect(
        output,
        contains(
          'CurrentAccountNotifier account removal account list restore failed: StateError',
        ),
      );
      expect(output, isNot(contains('private marker restore detail')));
      expect(output, isNot(contains('private account restore detail')));
      expect(
        container.read(keyringFallbackNoticeProvider),
        contains(KeyringFallbackNotice.profileStorageUnavailable),
      );
      final persistedAccounts = await store.load();
      expect(
        container
            .read(accountsProvider)
            .requireValue
            .map((savedAccount) => savedAccount.id)
            .toList(),
        persistedAccounts.map((savedAccount) => savedAccount.id).toList(),
      );
    },
  );

  test(
    'selected purge failure is not reported removed and retries safely',
    () async {
      final storage = FakeStorage();
      final store = AccountStore(storage);
      final accountA = Account(
        serverUrl: 'https://retry.example',
        token: 'retry-secret-token',
        userId: 'u1',
        displayName: 'Retry',
      );
      final accountB = Account(
        serverUrl: 'https://intact.example',
        token: 'intact-secret-token',
        userId: 'u2',
        displayName: 'Intact',
      );
      await store.save([accountA, accountB]);
      final envelopes = _RecordingEnvelopeCache(failuresRemaining: 1);
      final images = _RecordingImageCache(failuresRemaining: 1);
      final lifecycle = AccountCacheLifecycle();
      final container = ProviderContainer(
        overrides: [
          accountStoreProvider.overrideWithValue(store),
          envelopeCacheProvider.overrideWithValue(envelopes),
          imageCacheProvider.overrideWithValue(images),
          cacheLifecycleProvider.overrideWithValue(lifecycle),
          accountApiFactoryProvider.overrideWithValue(
            (account) => _LogoutApi(account.serverUrl, account.token),
          ),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(images.dispose);

      await container.read(accountsProvider.future);
      await container.read(currentAccountProvider.notifier).select(accountA);
      final failed = await container
          .read(accountRemovalProvider)
          .remove(accountA);
      expect(failed.status, AccountRemovalStatus.localCleanupFailed);
      expect(container.read(currentAccountProvider), same(accountA));
      expect((await store.load()).map((account) => account.id), [
        accountA.id,
        accountB.id,
      ]);
      expect(envelopes.purgedAccountIds, [accountA.id]);
      expect(images.purgedAccountIds, [accountA.id]);

      final retried = await container
          .read(accountRemovalProvider)
          .remove(accountA);
      expect(retried.status, AccountRemovalStatus.removed);
      expect(container.read(currentAccountProvider), isNull);
      expect(envelopes.purgedAccountIds, [accountA.id, accountA.id]);
      expect(images.purgedAccountIds, [accountA.id, accountA.id]);
      expect((await store.load()).map((account) => account.id), [accountB.id]);
    },
  );

  test(
    'pre-removal handles stay closed after successful reauthentication',
    () async {
      final storage = _FailingStorage();
      final store = AccountStore(storage);
      final account = Account(
        serverUrl: 'https://reauth.example',
        token: 'reauth-old-token',
        userId: 'u1',
        displayName: 'Reauth',
      );
      await store.save([account]);
      final lifecycle = AccountCacheLifecycle();
      final images = _RecordingImageCache(lifecycle: lifecycle);
      final container = ProviderContainer(
        overrides: [
          accountStoreProvider.overrideWithValue(store),
          envelopeCacheProvider.overrideWithValue(_RecordingEnvelopeCache()),
          imageCacheProvider.overrideWithValue(images),
          cacheLifecycleProvider.overrideWithValue(lifecycle),
        ],
      );
      addTearDown(container.dispose);

      final oldHandle = images.forAccount(account.id);
      await container.read(accountsProvider.future);
      await container.read(accountsProvider.notifier).remove(account.id);
      await container
          .read(accountsProvider.notifier)
          .upsert(account.copyWith(token: 'reauth-new-token'));

      await expectLater(
        oldHandle.putFile(
          'https://reauth.example/media/old.png',
          Uint8List.fromList('old'.codeUnits),
          key: 'old-handle',
        ),
        throwsA(isA<AccountCacheClosedException>()),
      );
    },
  );

  test(
    'pre-removal handles stay closed when durable reauthentication save fails',
    () async {
      final storage = _FailingStorage();
      final store = AccountStore(storage);
      final account = Account(
        serverUrl: 'https://failed-reauth.example',
        token: 'failed-reauth-old-token',
        userId: 'u1',
        displayName: 'Failed reauth',
      );
      await store.save([account]);
      final lifecycle = AccountCacheLifecycle();
      final images = _RecordingImageCache(lifecycle: lifecycle);
      final container = ProviderContainer(
        overrides: [
          accountStoreProvider.overrideWithValue(store),
          envelopeCacheProvider.overrideWithValue(_RecordingEnvelopeCache()),
          imageCacheProvider.overrideWithValue(images),
          cacheLifecycleProvider.overrideWithValue(lifecycle),
        ],
      );
      addTearDown(container.dispose);

      final oldHandle = images.forAccount(account.id);
      await container.read(accountsProvider.future);
      await container.read(accountsProvider.notifier).remove(account.id);
      storage.failNextWrite = true;
      await expectLater(
        container
            .read(accountsProvider.notifier)
            .upsert(account.copyWith(token: 'failed-reauth-new-token')),
        throwsA(isA<StateError>()),
      );

      await expectLater(
        oldHandle.putFile(
          'https://failed-reauth.example/media/old.png',
          Uint8List.fromList('old'.codeUnits),
          key: 'old-handle',
        ),
        throwsA(isA<AccountCacheClosedException>()),
      );
    },
  );

  test(
    'failed removal stays closed across reconstruction until a real retry purges storage',
    () async {
      final storage = FakeStorage();
      final store = AccountStore(storage);
      final accountA = Account(
        serverUrl: 'https://durable-removal.example',
        token: 'durable-a-token',
        userId: 'a',
        displayName: 'A',
      );
      final accountB = Account(
        serverUrl: 'https://durable-removal.example',
        token: 'durable-b-token',
        userId: 'b',
        displayName: 'B',
      );
      await store.save([accountA, accountB]);

      final root = await Directory.systemTemp.createTemp('durable_removal');
      addTearDown(() => root.delete(recursive: true));
      final seedLifecycle = AccountCacheLifecycle();
      final seedEnvelopes = EnvelopeCache(
        directory: root,
        lifecycle: seedLifecycle,
      );
      final envelopeKeyA = '${accountA.id}-projects';
      final envelopeKeyB = '${accountB.id}-projects';
      await seedEnvelopes.put(
        envelopeKeyA,
        Envelope.parse({
          'item': {'id': 'a', 'value': 'A'},
        }),
      );
      await seedEnvelopes.put(
        envelopeKeyB,
        Envelope.parse({
          'item': {'id': 'b', 'value': 'B'},
        }),
      );
      final legacyA =
          File(
              '${root.path}/envelope_cache/${base64Url.encode(utf8.encode(envelopeKeyA))}.json',
            )
            ..createSync(recursive: true)
            ..writeAsStringSync(
              jsonEncode({
                'item': {'id': 'a', 'value': 'legacy-A'},
              }),
            );

      final imageUrl = 'https://durable-removal.example/media/shared.png';
      final imageKeyA = plankaImageCacheKey(accountA.id, imageUrl);
      final imageKeyB = plankaImageCacheKey(accountB.id, imageUrl);
      final seedImages = AccountImageCacheManager(
        cacheLocation: _cacheLocationFor(root),
        createRepository: _cacheRepositoryAt(root),
        lifecycle: seedLifecycle,
      );
      await seedImages
          .forAccount(accountA.id)
          .putFile(imageUrl, Uint8List.fromList('A'.codeUnits), key: imageKeyA);
      await seedImages
          .forAccount(accountB.id)
          .putFile(imageUrl, Uint8List.fromList('B'.codeUnits), key: imageKeyB);
      await seedImages.dispose();

      final firstLifecycle = AccountCacheLifecycle();
      final firstEnvelopes = _FailOnceEnvelopeCache(
        directory: root,
        lifecycle: firstLifecycle,
      );
      final firstImages = AccountImageCacheManager(
        cacheLocation: _cacheLocationFor(root),
        createRepository: _cacheRepositoryAt(root),
        lifecycle: firstLifecycle,
      );
      final firstContainer = ProviderContainer(
        overrides: [
          accountStoreProvider.overrideWithValue(store),
          envelopeCacheProvider.overrideWithValue(firstEnvelopes),
          imageCacheProvider.overrideWithValue(firstImages),
          cacheLifecycleProvider.overrideWithValue(firstLifecycle),
        ],
      );
      await firstContainer.read(accountsProvider.future);
      await expectLater(
        firstContainer.read(accountsProvider.notifier).remove(accountA.id),
        throwsA(isA<CachePurgeException>()),
      );
      expect(
        (await store.load()).map((account) => account.id),
        contains(accountA.id),
      );
      expect(await store.loadRemovalFailures(), contains(accountA.id));
      expect(
        () => firstImages.forAccount(accountA.id),
        throwsA(isA<AccountCacheClosedException>()),
      );
      expect(
        (await firstImages
                .forAccount(accountB.id)
                .getFileFromCache(imageKeyB, ignoreMemCache: true))!
            .file
            .readAsString(),
        completion('B'),
      );
      await firstImages.dispose();
      firstContainer.dispose();

      final secondLifecycle = AccountCacheLifecycle();
      final secondEnvelopes = EnvelopeCache(
        directory: root,
        lifecycle: secondLifecycle,
      );
      final secondImages = AccountImageCacheManager(
        cacheLocation: _cacheLocationFor(root),
        createRepository: _cacheRepositoryAt(root),
        lifecycle: secondLifecycle,
      );
      final secondContainer = ProviderContainer(
        overrides: [
          accountStoreProvider.overrideWithValue(store),
          envelopeCacheProvider.overrideWithValue(secondEnvelopes),
          imageCacheProvider.overrideWithValue(secondImages),
          cacheLifecycleProvider.overrideWithValue(secondLifecycle),
        ],
      );
      await secondContainer.read(accountsProvider.future);
      expect(await store.loadRemovalFailures(), contains(accountA.id));
      await expectLater(
        secondContainer
            .read(accountsProvider.notifier)
            .upsert(accountA.copyWith(token: 'reauth-after-failure-token')),
        throwsA(isA<AccountCacheClosedException>()),
      );
      expect(await store.loadRemovalFailures(), contains(accountA.id));
      expect(
        secondEnvelopes.get(envelopeKeyA),
        throwsA(isA<AccountCacheClosedException>()),
      );
      expect(
        secondEnvelopes.put(
          envelopeKeyA,
          Envelope.parse({
            'item': {'id': 'a', 'value': 'new'},
          }),
        ),
        throwsA(isA<AccountCacheClosedException>()),
      );
      expect(
        () => secondImages.forAccount(accountA.id),
        throwsA(isA<AccountCacheClosedException>()),
      );
      expect((await secondEnvelopes.get(envelopeKeyB))!.raw, {
        'item': {'id': 'b', 'value': 'B'},
      });
      expect(
        (await secondImages
                .forAccount(accountB.id)
                .getFileFromCache(imageKeyB, ignoreMemCache: true))!
            .file
            .readAsString(),
        completion('B'),
      );

      await secondContainer.read(accountsProvider.notifier).remove(accountA.id);
      expect(await store.load(), hasLength(1));
      expect((await store.load()).single.id, accountB.id);
      expect(await store.loadRemovalFailures(), isEmpty);
      expect(
        secondEnvelopes.get(envelopeKeyA),
        throwsA(isA<AccountCacheClosedException>()),
      );
      expect(
        () => secondImages.forAccount(accountA.id),
        throwsA(isA<AccountCacheClosedException>()),
      );

      final coldEnvelopes = EnvelopeCache(directory: root);
      expect(await coldEnvelopes.get(envelopeKeyA), isNull);
      expect((await coldEnvelopes.get(envelopeKeyB))!.raw, {
        'item': {'id': 'b', 'value': 'B'},
      });
      final coldImages = AccountImageCacheManager(
        cacheLocation: _cacheLocationFor(root),
        createRepository: _cacheRepositoryAt(root),
      );
      expect(
        await coldImages
            .forAccount(accountA.id)
            .getFileFromCache(imageKeyA, ignoreMemCache: true),
        isNull,
      );
      expect(
        (await coldImages
                .forAccount(accountB.id)
                .getFileFromCache(imageKeyB, ignoreMemCache: true))!
            .file
            .readAsString(),
        completion('B'),
      );
      await coldImages.dispose();
      await secondImages.dispose();
      secondContainer.dispose();
      expect(await legacyA.exists(), isFalse);
    },
  );

  test('FileKeyValueStore read/write/delete round-trip', () async {
    final dir = await Directory.systemTemp.createTemp('planka_fkv');
    addTearDown(() => dir.deleteSync(recursive: true));
    final store = FileKeyValueStore(Directory('${dir.path}/store'));
    expect(await store.read('accounts'), isNull);
    await store.write('accounts', '[{"x":1}]');
    expect(await store.read('accounts'), '[{"x":1}]');
    await store.delete('accounts');
    expect(await store.read('accounts'), isNull);
  });

  test('login returns jwt and sets header', () async {
    final server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((req) {
      req.response.headers.contentType = ContentType.json;
      req.response.write('{"item":"jwt-abc"}');
      req.response.close();
    });
    final api = PlankaApi('http://127.0.0.1:${server.port}', null);
    expect(await api.login('demo@demo.demo', 'demo'), 'jwt-abc');
    await server.close();
  });

  test('non-2xx throws ApiException with statusCode', () async {
    final server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((req) {
      req.response.statusCode = 401;
      req.response.headers.contentType = ContentType.json;
      req.response.write('{"code":"E_UNAUTHORIZED","message":"nope"}');
      req.response.close();
    });
    final api = PlankaApi('http://127.0.0.1:${server.port}', 'bad');
    await expectLater(
      api.get('/users/me'),
      throwsA(
        isA<ApiException>().having((e) => e.statusCode, 'statusCode', 401),
      ),
    );
    await server.close();
  });

  test('bearer header sent when token set', () async {
    String? seenAuth;
    final server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((req) {
      seenAuth = req.headers.value('authorization');
      req.response.headers.contentType = ContentType.json;
      req.response.write('{"item":{"id":"1"}}');
      req.response.close();
    });
    final api = PlankaApi('http://127.0.0.1:${server.port}', 'tok');
    await api.get('/users/me');
    expect(seenAuth, 'Bearer tok');
    await server.close();
  });
}
