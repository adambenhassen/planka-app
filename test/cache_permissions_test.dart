import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:planka_app/api/envelope.dart';
import 'package:planka_app/api/planka_api.dart';
import 'package:planka_app/cache_lifecycle.dart';
import 'package:planka_app/cache_permissions.dart';
import 'package:planka_app/cache_purge.dart';
import 'package:planka_app/state/envelope_cache.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

int _mode(String path) => FileStat.statSync(path).mode & 0x1FF;

void _useSqliteIndex() {
  databaseFactory = databaseFactoryFfi;
  if (Platform.isMacOS) return;
  // Exercise the macOS SQLite store on a Linux test host too.
  final realFactory = indexStoreFactory;
  addTearDown(() => indexStoreFactory = realFactory);
  indexStoreFactory = (path) =>
      CacheObjectProvider(path: p.setExtension(path, '.db'));
}

void _forceTemporaryMode(int mode) {
  final realObserver = permissionCheckObserver;
  addTearDown(() => permissionCheckObserver = realObserver);
  permissionCheckObserver = (path) {
    realObserver(path);
    if (p.basename(path).endsWith('.tmp') && File(path).existsSync()) {
      Process.runSync('chmod', [mode.toRadixString(8), path]);
    }
  };
}

void main() {
  final posix = Platform.isLinux || Platform.isMacOS;
  final defaultFallbackDirectory = cacheFallbackDirectory;

  late Directory root;
  late Directory pathFixtures;

  setUp(() {
    root = Directory.systemTemp.createTempSync('cache_permissions_test');
    pathFixtures = Directory(
      p.join(Directory.current.path, '.dart_tool', 'cache-paths-$pid'),
    )..createSync(recursive: true);
    final realHomeDirectory = homeDirectory;
    final realXdgDataHomePath = linuxXdgDataHomePath;
    final realSharedRoots = cacheSharedTemporaryRoots;
    final realFallbackDirectory = cacheFallbackDirectory;
    homeDirectory = () => pathFixtures.path;
    linuxXdgDataHomePath = () => p.join(pathFixtures.path, 'xdg-data-home');
    cacheSharedTemporaryRoots = () => [
      '/tmp',
      '/var/tmp',
      p.join(pathFixtures.path, 'shared-root'),
    ];
    cacheFallbackDirectory = (appName) async =>
        Directory(p.join(pathFixtures.path, 'fallback', appName));
    addTearDown(() {
      homeDirectory = realHomeDirectory;
      linuxXdgDataHomePath = realXdgDataHomePath;
      cacheSharedTemporaryRoots = realSharedRoots;
      cacheFallbackDirectory = realFallbackDirectory;
      pathFixtures.deleteSync(recursive: true);
    });
  });

  tearDown(() => root.deleteSync(recursive: true));

  test('the UI isolate responds while owner-only open is delayed', () async {
    if (!posix) return;
    final real = cacheFileSyscallOverridesForTesting;
    addTearDown(() => cacheFileSyscallOverridesForTesting = real);
    final requests = ReceivePort();
    addTearDown(requests.close);
    final port = requests.sendPort;
    requests.listen((path) => File(path as String).createSync());
    cacheFileSyscallOverridesForTesting = CacheFileSyscallOverrides(
      open: (path, flags, mode) {
        final reply = File('$path.reply');
        port.send(reply.path);
        final elapsed = Stopwatch()..start();
        while (!reply.existsSync()) {
          if (elapsed.elapsed > const Duration(seconds: 2)) {
            throw StateError('UI isolate did not respond during open');
          }
          sleep(const Duration(milliseconds: 5));
        }
        return real.open(path, flags, mode);
      },
      fchmod: real.fchmod,
      close: real.close,
      errno: real.errno,
    );
    final path = p.join(root.path, 'delayed');
    expect(await createCacheFileOwnerOnly(path), isTrue);
    expect(_mode(path), 0x180);
  });

  test('writeCacheFile creates the file owner-only before writing', () async {
    if (!posix) return;
    final realSyscalls = cacheFileSyscallOverridesForTesting;
    addTearDown(() => cacheFileSyscallOverridesForTesting = realSyscalls);
    final opened = ReceivePort();
    addTearDown(opened.close);
    final port = opened.sendPort;
    cacheFileSyscallOverridesForTesting = CacheFileSyscallOverrides(
      open: (path, flags, mode) {
        if (p.basename(path).endsWith('.tmp')) port.send(mode);
        return realSyscalls.open(path, flags, mode);
      },
      fchmod: realSyscalls.fchmod,
      close: realSyscalls.close,
      errno: realSyscalls.errno,
    );
    final realObserver = permissionCheckObserver;
    addTearDown(() => permissionCheckObserver = realObserver);
    final sizesBeforeRestriction = <int>[];
    final modesBeforeRestriction = <int>[];
    permissionCheckObserver = (path) {
      if (p.basename(path).endsWith('.tmp') && File(path).existsSync()) {
        sizesBeforeRestriction.add(File(path).lengthSync());
        modesBeforeRestriction.add(_mode(path));
      }
    };
    final file = File(p.join(root.path, 'entry.json'));
    await writeCacheFile(file, '{"ok":true}');

    expect(await opened.first, 0x180); // 0600 passed to open.
    expect(sizesBeforeRestriction, [0]);
    expect(modesBeforeRestriction, [0x180]); // 0600 at creation time.
    expect(file.readAsStringSync(), '{"ok":true}');
    expect(_mode(file.path), 0x180); // 0600
  });

  test(
    'createCacheFileOwnerOnly only treats EEXIST as an existing path',
    () async {
      if (!posix) return;
      final file = File(p.join(root.path, 'existing.json'))
        ..writeAsStringSync('keep');
      final realSyscalls = cacheFileSyscallOverridesForTesting;
      addTearDown(() => cacheFileSyscallOverridesForTesting = realSyscalls);
      cacheFileSyscallOverridesForTesting = CacheFileSyscallOverrides(
        open: (_, _, _) => -1,
        fchmod: (_, _) => throw StateError('fchmod after failed open'),
        close: realSyscalls.close,
        errno: () => 17, // EEXIST on Linux and macOS.
      );

      expect(await createCacheFileOwnerOnly(file.path), isFalse);

      cacheFileSyscallOverridesForTesting = CacheFileSyscallOverrides(
        open: (_, _, _) => -1,
        fchmod: realSyscalls.fchmod,
        close: realSyscalls.close,
        errno: () => 13, // EACCES must not be mistaken for EEXIST.
      );
      await expectLater(
        createCacheFileOwnerOnly(file.path),
        throwsA(
          isA<CacheFileCreationException>()
              .having((error) => error.operation, 'operation', 'open')
              .having((error) => error.errorCode, 'errno', 13),
        ),
      );
      expect(file.readAsStringSync(), 'keep');
    },
  );

  test(
    'a failed fchmod removes the newly created file and reports errno',
    () async {
      if (!posix) return;
      final file = File(p.join(root.path, 'fchmod-failure.json'));
      final realSyscalls = cacheFileSyscallOverridesForTesting;
      addTearDown(() => cacheFileSyscallOverridesForTesting = realSyscalls);
      cacheFileSyscallOverridesForTesting = CacheFileSyscallOverrides(
        open: realSyscalls.open,
        fchmod: (_, _) => -1,
        close: realSyscalls.close,
        errno: () => 13,
      );

      await expectLater(
        createCacheFileOwnerOnly(file.path),
        throwsA(
          isA<CacheFileCreationException>()
              .having((error) => error.operation, 'operation', 'fchmod')
              .having((error) => error.errorCode, 'errno', 13),
        ),
      );
      expect(file.existsSync(), isFalse);
    },
  );

  test(
    'a failed close removes the newly created file and reports errno',
    () async {
      if (!posix) return;
      final file = File(p.join(root.path, 'close-failure.json'));
      final realSyscalls = cacheFileSyscallOverridesForTesting;
      addTearDown(() => cacheFileSyscallOverridesForTesting = realSyscalls);
      cacheFileSyscallOverridesForTesting = CacheFileSyscallOverrides(
        open: realSyscalls.open,
        fchmod: realSyscalls.fchmod,
        close: (descriptor) {
          realSyscalls.close(descriptor);
          return -1;
        },
        errno: () => 5,
      );

      await expectLater(
        createCacheFileOwnerOnly(file.path),
        throwsA(
          isA<CacheFileCreationException>()
              .having((error) => error.operation, 'operation', 'close')
              .having((error) => error.errorCode, 'errno', 5),
        ),
      );
      expect(file.existsSync(), isFalse);
    },
  );

  test(
    'failed fchmod logs when a concurrent write makes the file non-empty',
    () async {
      if (!posix) return;
      final file = File(p.join(root.path, 'fchmod-non-empty.json'));
      final realSyscalls = cacheFileSyscallOverridesForTesting;
      addTearDown(() => cacheFileSyscallOverridesForTesting = realSyscalls);
      final messages = <String>[];
      final realDebugPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) messages.add(message);
      };
      addTearDown(() => debugPrint = realDebugPrint);
      cacheFileSyscallOverridesForTesting = CacheFileSyscallOverrides(
        open: (path, flags, mode) {
          final descriptor = realSyscalls.open(path, flags, mode);
          File(path).writeAsStringSync('concurrent bytes');
          return descriptor;
        },
        fchmod: (_, _) => -1,
        close: realSyscalls.close,
        errno: () => 13,
      );

      await expectLater(
        createCacheFileOwnerOnly(file.path),
        throwsA(
          isA<CacheFileCreationException>()
              .having((error) => error.operation, 'operation', 'fchmod'),
        ),
      );

      expect(file.readAsStringSync(), 'concurrent bytes');
      expect(
        messages,
        contains(
          startsWith(
            'new owner-only cache file cleanup skipped because it is non-empty',
          ),
        ),
      );
    },
  );

  test('writeCacheFile restricts an existing world-readable file', () async {
    if (!posix) return;
    final file = File(p.join(root.path, 'legacy.json'))
      ..writeAsStringSync('old');
    await Process.run('chmod', ['644', file.path]);

    await writeCacheFile(file, 'new');

    expect(file.readAsStringSync(), 'new');
    expect(_mode(file.path), 0x180);
  });

  test(
    'restrictCacheTree sets directories to 0700 and files to 0600',
    () async {
      if (!posix) return;
      final nested = Directory(p.join(root.path, 'account-a', 'bucket'))
        ..createSync(recursive: true);
      final file = File(p.join(nested.path, 'envelope.json'))
        ..writeAsStringSync('{}');
      await Process.run('chmod', ['755', root.path]);
      await Process.run('chmod', ['755', nested.path]);
      await Process.run('chmod', ['644', file.path]);

      await restrictCacheTree(root.path);

      expect(_mode(root.path), 0x1C0); // 0700
      expect(_mode(nested.path), 0x1C0);
      expect(_mode(file.path), 0x180);
    },
  );

  test('restrictCacheTree never chmods through a symlink', () async {
    if (!posix) return;
    final outside = File(p.join(root.path, 'outside.txt'))
      ..writeAsStringSync('not ours');
    await Process.run('chmod', ['644', outside.path]);
    final cacheRoot = Directory(p.join(root.path, 'cache'))..createSync();
    Link(p.join(cacheRoot.path, 'link.json')).createSync(outside.path);

    await restrictCacheTree(cacheRoot.path);

    expect(_mode(outside.path), 0x1A4); // 0644 untouched
  });

  test(
    'a signed-out upgrade restricts existing board and image caches',
    () async {
      if (!posix) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final realPlatform = cachePlatformName;
      addTearDown(() => cachePlatformName = realPlatform);
      cachePlatformName = () => 'macos';
      final support = Directory(p.join(pathFixtures.path, 'signed-out-support'))
        ..createSync(recursive: true);
      final temporary = Directory(
        p.join(pathFixtures.path, 'signed-out-temporary'),
      )..createSync(recursive: true);
      final boardBucket = Directory(
        p.join(support.path, 'envelope_cache', 'account-a'),
      )..createSync(recursive: true);
      final board = File(p.join(boardBucket.path, 'board.json'))
        ..writeAsStringSync('{"board":"offline"}');
      final imageHash = List.filled(64, 'd').join();
      final images = Directory(p.join(support.path, 'planka-images-$imageHash'))
        ..createSync();
      final image = File(p.join(images.path, 'image.bin'))
        ..writeAsStringSync('offline image');
      final index = File(p.join(support.path, 'planka-images-$imageHash.json'))
        ..writeAsStringSync('[]');
      final sidecars = [
        for (final suffix in const ['-wal', '-shm', '-journal'])
          File(p.join(support.path, 'planka-images-$imageHash.db$suffix'))
            ..writeAsStringSync('sidecar'),
      ];
      final temporaryImages = Directory(
        p.join(temporary.path, 'planka-images-${List.filled(64, 'f').join()}'),
      )..createSync();
      final temporaryImage = File(p.join(temporaryImages.path, 'image.bin'))
        ..writeAsStringSync('offline image');
      await Process.run('chmod', ['755', boardBucket.parent.path]);
      await Process.run('chmod', ['755', boardBucket.path]);
      await Process.run('chmod', ['644', board.path]);
      await Process.run('chmod', ['755', images.path]);
      await Process.run('chmod', ['644', image.path]);
      await Process.run('chmod', ['644', index.path]);
      for (final sidecar in sidecars) {
        await Process.run('chmod', ['644', sidecar.path]);
      }
      await Process.run('chmod', ['755', temporaryImages.path]);
      await Process.run('chmod', ['644', temporaryImage.path]);

      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        return switch (call.method) {
          'getApplicationSupportDirectory' => support.path,
          'getTemporaryDirectory' => temporary.path,
          _ => null,
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      // No account or cache manager is opened during this upgrade preparation.
      await prepareDesktopCachePermissionsAtLaunch();

      expect(_mode(boardBucket.parent.path), 0x1C0);
      expect(_mode(boardBucket.path), 0x1C0);
      expect(_mode(board.path), 0x180);
      expect(_mode(images.path), 0x1C0);
      expect(_mode(image.path), 0x180);
      expect(_mode(index.path), 0x180);
      for (final sidecar in sidecars) {
        expect(_mode(sidecar.path), 0x180, reason: sidecar.path);
      }
      expect(_mode(temporaryImages.path), 0x1C0);
      expect(_mode(temporaryImage.path), 0x180);
    },
  );

  test(
    'a signed-out Linux upgrade secures the existing default support path',
    () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final home = Directory(p.join(pathFixtures.path, 'changed-xdg-home'))
        ..createSync(recursive: true);
      final defaultSupport = Directory(
        p.join(home.path, '.local', 'share', 'app.planka.planka_app'),
      )..createSync(recursive: true);
      final activeDataHome = Directory(
        p.join(pathFixtures.path, 'changed-xdg-data'),
      )..createSync(recursive: true);
      final activeSupport = Directory(
        p.join(activeDataHome.path, 'app.planka.planka_app'),
      )..createSync(recursive: true);
      final temporary = Directory(
        p.join(pathFixtures.path, 'changed-xdg-temporary'),
      )..createSync(recursive: true);

      final boardDirectory = Directory(
        p.join(defaultSupport.path, 'envelope_cache', 'account-default'),
      )..createSync(recursive: true);
      final board = File(p.join(boardDirectory.path, 'board.json'))
        ..writeAsStringSync('{"board":"legacy default"}');
      const imageHash =
          'abababababababababababababababababababababababababababababababab';
      final images = Directory(
        p.join(defaultSupport.path, 'planka-images-$imageHash'),
      )..createSync();
      final image = File(p.join(images.path, 'image.bin'))
        ..writeAsStringSync('legacy image');
      final index = File(
        p.join(defaultSupport.path, 'planka-images-$imageHash.json'),
      )..writeAsStringSync('[]');
      await Process.run('chmod', ['755', boardDirectory.parent.path]);
      await Process.run('chmod', ['755', boardDirectory.path]);
      await Process.run('chmod', ['644', board.path]);
      await Process.run('chmod', ['755', images.path]);
      await Process.run('chmod', ['644', image.path]);
      await Process.run('chmod', ['644', index.path]);

      final realPlatform = cachePlatformName;
      final realHomeDirectory = homeDirectory;
      final realXdgDataHomePath = linuxXdgDataHomePath;
      final realFallbackDirectory = cacheFallbackDirectory;
      addTearDown(() {
        cachePlatformName = realPlatform;
        homeDirectory = realHomeDirectory;
        linuxXdgDataHomePath = realXdgDataHomePath;
        cacheFallbackDirectory = realFallbackDirectory;
        resetCachePermissionProcessStateForTesting();
      });
      cachePlatformName = () => 'linux';
      homeDirectory = () => home.path;
      linuxXdgDataHomePath = () => activeDataHome.path;
      cacheFallbackDirectory = (appName) async =>
          Directory(p.join(home.path, '.cache', appName));

      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        return switch (call.method) {
          'getApplicationSupportDirectory' => activeSupport.path,
          'getTemporaryDirectory' => temporary.path,
          _ => null,
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      await prepareDesktopCachePermissionsAtLaunch();

      expect(_mode(boardDirectory.parent.path), 0x1C0);
      expect(_mode(boardDirectory.path), 0x1C0);
      expect(_mode(board.path), 0x180);
      expect(_mode(images.path), 0x1C0);
      expect(_mode(image.path), 0x180);
      expect(_mode(index.path), 0x180);
      expect(activeSupport.existsSync(), isTrue);
    },
  );

  test(
    'a signed-out Linux upgrade secures owned caches in support and fallback',
    () async {
      if (!Platform.isLinux) return;
      final home = Directory(p.join(pathFixtures.path, 'unsafe-upgrade-home'))
        ..createSync(recursive: true);
      final realPlatform = cachePlatformName;
      final realXdgDataHomePath = linuxXdgDataHomePath;
      final realHomeDirectory = homeDirectory;
      final realFallbackDirectory = cacheFallbackDirectory;
      final realNsswitchConfiguration = cacheNsswitchConfiguration;
      final realPrimaryGroupProcess = cachePrimaryGroupProcess;
      addTearDown(() {
        cachePlatformName = realPlatform;
        linuxXdgDataHomePath = realXdgDataHomePath;
        homeDirectory = realHomeDirectory;
        cacheFallbackDirectory = realFallbackDirectory;
        cacheNsswitchConfiguration = realNsswitchConfiguration;
        cachePrimaryGroupProcess = realPrimaryGroupProcess;
        resetCachePermissionProcessStateForTesting();
      });
      cachePlatformName = () => 'linux';
      homeDirectory = () => home.path;
      linuxXdgDataHomePath = () => p.join(home.path, '.local', 'share');
      cacheFallbackDirectory = defaultFallbackDirectory;
      cacheNsswitchConfiguration = () async =>
          'passwd: files sss\ngroup: files sss\n';
      resetCachePermissionProcessStateForTesting();

      const appName = 'app.planka.planka_app';
      final support = Directory(
        p.join(home.path, '.local', 'share', appName),
      );
      await support.parent.create(recursive: true);
      final supportTarget = Directory(
        p.join(pathFixtures.path, 'unsafe-upgrade-support-target'),
      )..createSync(recursive: true);
      Link(support.path).createSync(supportTarget.path);
      final fallback = await cacheFallbackDirectory(appName);
      await fallback.parent.create(recursive: true);
      final fallbackTarget = Directory(
        p.join(fallback.parent.path, 'unsafe-upgrade-fallback-target'),
      )..createSync(recursive: true);
      Link(fallback.path).createSync(fallbackTarget.path);

      Future<List<String>> seedCache(Directory location, String name) async {
        final boardDirectory = Directory(
          p.join(location.path, 'envelope_cache', 'account-$name'),
        )..createSync(recursive: true);
        final board = File(p.join(boardDirectory.path, 'board.json'))
          ..writeAsStringSync('{"board":"$name"}');
        final imageHash = List.filled(64, name == 'support' ? 'a' : 'b').join();
        final images = Directory(
          p.join(location.path, 'planka-images-$imageHash'),
        )..createSync();
        final image = File(p.join(images.path, 'image.bin'))
          ..writeAsStringSync('image-$name');
        final index = File(
          p.join(location.path, 'planka-images-$imageHash.json'),
        )..writeAsStringSync('[]');
        await Process.run('chmod', ['755', boardDirectory.parent.path]);
        await Process.run('chmod', ['755', boardDirectory.path]);
        await Process.run('chmod', ['644', board.path]);
        await Process.run('chmod', ['755', images.path]);
        await Process.run('chmod', ['644', image.path]);
        await Process.run('chmod', ['644', index.path]);
        return [
          boardDirectory.parent.path,
          boardDirectory.path,
          board.path,
          images.path,
          image.path,
          index.path,
        ];
      }

      final supportEntries = await seedCache(supportTarget, 'support');
      final fallbackEntries = await seedCache(fallbackTarget, 'fallback');
      await Process.run('chmod', ['0775', home.path]);

      // No account or cache manager is opened during this signed-out upgrade.
      await prepareDesktopCachePermissionsAtLaunch();

      for (final path in [...supportEntries, ...fallbackEntries]) {
        final expectedMode =
            FileSystemEntity.typeSync(path, followLinks: false) ==
                FileSystemEntityType.directory
            ? 0x1C0
            : 0x180;
        expect(_mode(path), expectedMode, reason: path);
      }
      expect(
        FileSystemEntity.typeSync(support.path, followLinks: false),
        FileSystemEntityType.link,
      );
      expect(
        FileSystemEntity.typeSync(fallback.path, followLinks: false),
        FileSystemEntityType.link,
      );
    },
  );

  test(
    'startup and first cache access share tree sweeps and board buckets',
    () async {
      if (!posix) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final realPlatform = cachePlatformName;
      addTearDown(() => cachePlatformName = realPlatform);
      cachePlatformName = () => 'macos';
      final support = Directory(
        p.join(pathFixtures.path, 'shared-sweep-support'),
      )..createSync(recursive: true);
      final temporary = Directory(
        p.join(pathFixtures.path, 'shared-sweep-temporary'),
      )..createSync(recursive: true);
      const account = 'https://planka.example#shared-sweep';
      final bucketName = 'account-${sha256.convert(utf8.encode(account))}';
      final boardRoot = Directory(p.join(support.path, 'envelope_cache'))
        ..createSync();
      final boardBucket = Directory(p.join(boardRoot.path, bucketName))
        ..createSync();
      final board = File(p.join(boardBucket.path, 'board.json'))
        ..writeAsStringSync('{}');
      final imageRoot = Directory(
        p.join(temporary.path, 'planka-images-${List.filled(64, 'a').join()}'),
      )..createSync();
      final image = File(p.join(imageRoot.path, 'legacy.bin'))
        ..writeAsStringSync('legacy image');
      for (final directory in [boardRoot, boardBucket, imageRoot]) {
        await Process.run('chmod', ['755', directory.path]);
      }
      for (final file in [board, image]) {
        await Process.run('chmod', ['644', file.path]);
      }

      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        return switch (call.method) {
          'getApplicationSupportDirectory' => support.path,
          'getTemporaryDirectory' => temporary.path,
          _ => null,
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final sweepPaths = <String>[];
      final realSweepObserver = cacheTreeSweepObserver;
      addTearDown(() => cacheTreeSweepObserver = realSweepObserver);
      cacheTreeSweepObserver = sweepPaths.add;

      await prepareDesktopCachePermissionsAtLaunch();

      const sweepMarker = '.cache-permissions-sweep-v1';
      expect(File(p.join(boardRoot.path, sweepMarker)).existsSync(), isTrue);
      expect(File(p.join(imageRoot.path, sweepMarker)).existsSync(), isTrue);
      expect(
        File(p.join(boardRoot.path, '.prepared-$bucketName')).existsSync(),
        isTrue,
      );

      final lifecycle = AccountCacheLifecycle()..register(account);
      final envelopeCache = EnvelopeCache(
        directory: support,
        lifecycle: lifecycle,
      );
      await envelopeCache.put(
        '$account-board',
        Envelope(item: const {}, items: const [], included: Included(null)),
      );
      if (Platform.isMacOS) {
        final previousIndexStoreFactory = indexStoreFactory;
        indexStoreFactory = (index) => JsonCacheInfoRepository.withFile(
          File(index),
        );
        addTearDown(() => indexStoreFactory = previousIndexStoreFactory);
      }
      final mediaCache = AccountImageCacheManager(lifecycle: lifecycle);
      addTearDown(mediaCache.dispose);
      const imageUrl = 'https://planka.example/media/shared-sweep.png';
      expect(
        await mediaCache
            .forAccount(account)
            .getFileFromCache(
              plankaImageCacheKey(account, imageUrl),
              ignoreMemCache: true,
            ),
        isNull,
      );

      expect(File(p.join(boardRoot.path, '.owner-only')).existsSync(), isFalse);
      expect(File(p.join(imageRoot.path, '.owner-only')).existsSync(), isFalse);
      expect(sweepPaths.where((path) => path == boardRoot.path), hasLength(1));
      expect(sweepPaths.where((path) => path == imageRoot.path), hasLength(1));
      expect(sweepPaths, isNot(contains(boardBucket.path)));
      expect(_mode(board.path), 0x180);
      expect(_mode(image.path), 0x180);
    },
  );

  test('a cache sweep marker read failure is logged', () async {
    if (!posix) return;
    TestWidgetsFlutterBinding.ensureInitialized();
    final support = Directory(
      p.join(pathFixtures.path, 'unreadable-sweep-marker'),
    )..createSync(recursive: true);
    final boardRoot = Directory(p.join(support.path, 'envelope_cache'))
      ..createSync();
    final marker = File(p.join(boardRoot.path, '.cache-permissions-sweep-v1'))
      ..writeAsBytesSync([0xff]);
    await Process.run('chmod', ['600', marker.path]);
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      return call.method == 'getApplicationSupportDirectory'
          ? support.path
          : null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final messages = <String>[];
    final realDebugPrint = debugPrint;
    addTearDown(() => debugPrint = realDebugPrint);
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) messages.add(message);
    };

    await prepareDesktopCachePermissionsAtLaunch();

    expect(
      messages,
      contains(startsWith('cache permission sweep marker read failed')),
    );
  });

  test(
    'startup continues sweeping independent roots after one root fails',
    () async {
      if (!posix) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final support = Directory(p.join(pathFixtures.path, 'partial-sweep'))
        ..createSync(recursive: true);
      final failedRoot = Directory(p.join(support.path, 'envelope_cache'))
        ..createSync();
      final failedBoard = File(p.join(failedRoot.path, 'board.json'))
        ..writeAsStringSync('{}');
      final nextRoot = Directory(
        p.join(support.path, 'envelope_cache_invalidations'),
      )..createSync();
      final nextMarker = File(p.join(nextRoot.path, 'account.json'))
        ..writeAsStringSync('{}');
      final imageHash = List.filled(64, 'e').join();
      final images = Directory(p.join(support.path, 'planka-images-$imageHash'))
        ..createSync();
      final image = File(p.join(images.path, 'image.bin'))
        ..writeAsStringSync('image');
      final index = File(p.join(support.path, 'planka-images-$imageHash.json'))
        ..writeAsStringSync('[]');
      for (final directory in [failedRoot, nextRoot, images]) {
        await Process.run('chmod', ['755', directory.path]);
      }
      for (final file in [failedBoard, nextMarker, image, index]) {
        await Process.run('chmod', ['644', file.path]);
      }

      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        return call.method == 'getApplicationSupportDirectory'
            ? support.path
            : null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final realChmod = chmodProcess;
      addTearDown(() => chmodProcess = realChmod);
      chmodProcess = (executable, arguments) async {
        if (arguments.contains(failedRoot.path)) {
          return ProcessResult(0, 1, '', 'chmod denied');
        }
        return realChmod(executable, arguments);
      };

      await prepareDesktopCachePermissionsAtLaunch();

      expect(_mode(failedRoot.path), 0x1ED); // The injected chmod failure.
      expect(_mode(failedBoard.path), 0x1A4);
      expect(_mode(nextRoot.path), 0x1C0);
      expect(_mode(nextMarker.path), 0x180);
      expect(_mode(images.path), 0x1C0);
      expect(_mode(image.path), 0x180);
      expect(_mode(index.path), 0x180);
    },
  );

  test('a completed root sweep is skipped on the next launch', () async {
      if (!posix) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final support = Directory(p.join(pathFixtures.path, 'marked-sweep'))
        ..createSync(recursive: true);
      final boardRoot = Directory(p.join(support.path, 'envelope_cache'))
        ..createSync();
      final board = File(p.join(boardRoot.path, 'board.json'))
        ..writeAsStringSync('{}');

      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        return call.method == 'getApplicationSupportDirectory'
            ? support.path
            : null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      await prepareDesktopCachePermissionsAtLaunch();
      expect(_mode(board.path), 0x180);

      // Widen a file to make a repeat walk observable after process reset.
      await Process.run('chmod', ['644', board.path]);
      resetCachePermissionProcessStateForTesting();
      var boardChmodAttempts = 0;
      final realChmod = chmodProcess;
      addTearDown(() => chmodProcess = realChmod);
      chmodProcess = (executable, arguments) async {
        if (arguments.contains(board.path)) boardChmodAttempts++;
        return realChmod(executable, arguments);
      };

      await prepareDesktopCachePermissionsAtLaunch();

      expect(boardChmodAttempts, 0);
      expect(_mode(board.path), 0x1A4);
      await Process.run('chmod', ['600', board.path]);
  });

  test('restrictCacheFile on a missing path is a no-op', () async {
    await restrictCacheFile(p.join(root.path, 'missing.json'));
    expect(File(p.join(root.path, 'missing.json')).existsSync(), isFalse);
  });

  test(
    'restrictCacheIndex restricts the index and its SQLite sidecars',
    () async {
      if (!posix) return;
      final index = p.join(root.path, 'planka-images-x.db');
      final names = ['', '-journal', '-wal', '-shm'];
      for (final suffix in names) {
        File('$index$suffix').writeAsStringSync('db');
        await Process.run('chmod', ['644', '$index$suffix']);
      }

      await restrictCacheIndex(index);

      for (final suffix in names) {
        expect(_mode('$index$suffix'), 0x180, reason: suffix); // 0600
      }
    },
  );

  test('restrictCacheIndex skips sidecars that do not exist', () async {
    final index = p.join(root.path, 'planka-images-y.db');
    await restrictCacheIndex(index);
    expect(File(index).existsSync(), isFalse);
  });

  test('only the shared temporary directories count as shared', () {
    expect(isSharedTemporaryPath('/tmp'), isTrue);
    expect(isSharedTemporaryPath('/tmp/planka'), isTrue);
    expect(isSharedTemporaryPath('/var/tmp/planka'), isTrue);
    expect(isSharedTemporaryPath('/tmp2/planka'), isFalse);
    expect(isSharedTemporaryPath('/home/user/.local/share/planka'), isFalse);
  });

  test(
    'a shared temporary support directory redirects and logs the path',
    () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      return switch (call.method) {
        'getApplicationSupportDirectory' => '/tmp/planka-redirect-$pid',
        _ => null,
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final realFallback = cacheFallbackDirectory;
    addTearDown(() => cacheFallbackDirectory = realFallback);
    // Not under the system temporary directory, which is /tmp on Linux.
    final fallback = Directory(
      p.join(Directory.current.path, '.dart_tool', 'redirect-fallback-$pid'),
    );
    addTearDown(() {
      if (fallback.existsSync()) fallback.deleteSync(recursive: true);
    });
    cacheFallbackDirectory = (appName) async {
      expect(appName, 'app.planka.planka_app');
      return fallback;
    };
    final messages = <String>[];
    final realDebugPrint = debugPrint;
    addTearDown(() => debugPrint = realDebugPrint);
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) messages.add(message);
    };

    final support = await prepareCacheSupportDirectory();

    expect(support.path, fallback.path);
    expect(messages, contains(contains(fallback.path)));
    },
  );

  test('delayed cache cleanup skips a closed SQLite index', () async {
    if (!posix) return;
    TestWidgetsFlutterBinding.ensureInitialized();
    _useSqliteIndex();
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final support = Directory(p.join(pathFixtures.path, 'sqlite'))..createSync();
    messenger.setMockMethodCallHandler(channel, (_) async => support.path);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final index = ownerOnlyCacheInfoRepositoryForTesting('late-cleanup');
    expect(await index.open(), isTrue);
    await index.close();

    // CacheStore's cleanup timer can outlive the manager that scheduled it.
    expect(await index.getObjectsOverCapacity(1), isEmpty);
    expect(await index.getOldObjects(Duration.zero), isEmpty);
    expect(await index.deleteAll([]), 0);
    expect(await index.deleteAll([1]), 0);
  });

  test('macOS restart reads and purges the private fallback', () async {
    if (!posix) return;
    TestWidgetsFlutterBinding.ensureInitialized();
    final realPlatform = cachePlatformName;
    final realFallback = cacheFallbackDirectory;
    addTearDown(() {
      cachePlatformName = realPlatform;
      cacheFallbackDirectory = realFallback;
    });
    cachePlatformName = () => 'macos';
    final fallback = Directory(p.join(pathFixtures.path, 'macos-fallback'))
      ..createSync(recursive: true);
    cacheFallbackDirectory = (appName) async => fallback;
    const account = 'https://planka.example#macos-fallback-purge';
    final boardBucket = Directory(
      p.join(
        fallback.path,
        'envelope_cache',
        'account-${sha256.convert(utf8.encode(account))}',
      ),
    );
    final realOwnership = cacheOwnershipProcess;
    addTearDown(() => cacheOwnershipProcess = realOwnership);
    final uid = (await Process.run('id', ['-u'])).stdout.toString().trim();
    cacheOwnershipProcess = (executable, arguments) async {
      if (executable == 'id') return ProcessResult(0, 0, '$uid\n', '');
      if (executable == 'stat') {
        return ProcessResult(
          0,
          0,
          arguments.skip(2).map((_) => uid).join('\n'),
          '',
        );
      }
      return realOwnership(executable, arguments);
    };

    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var support = p.join(pathFixtures.path, 'shared-root', 'support');
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getTemporaryDirectory') return root.path;
      return call.method == 'getApplicationSupportDirectory'
          ? support
          : null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    expect((await prepareCacheSupportDirectory()).path, fallback.path);
    const boardKey = '$account-projects';
    await EnvelopeCache(lifecycle: AccountCacheLifecycle()).put(
      boardKey,
      Envelope.parse({
        'item': {'id': 'offline-board', 'name': 'offline'},
      }),
    );
    expect(boardBucket.existsSync(), isTrue);
    _useSqliteIndex();
    const url = 'https://planka.example/media/offline.png';
    final key = plankaImageCacheKey(account, url);
    final seed = AccountImageCacheManager(lifecycle: AccountCacheLifecycle());
    await seed
        .forAccount(account)
        .putFile(url, Uint8List.fromList([42]), key: key);
    await seed.dispose();
    final database = 'planka-images-${sha256.convert(utf8.encode(account))}.db';
    expect(File(p.join(fallback.path, database)).existsSync(), isTrue);

    resetCachePermissionProcessStateForTesting();
    support = p.join(pathFixtures.path, 'normal-support');
    Directory(support).createSync();
    final directories = await cacheSupportDirectoriesForPurge();

    expect(
      directories.map((directory) => p.normalize(directory.path)),
      contains(p.normalize(fallback.path)),
    );

    resetCachePermissionProcessStateForTesting();
    final board = await EnvelopeCache(
      lifecycle: AccountCacheLifecycle(),
    ).get(boardKey);
    final cold = AccountImageCacheManager(lifecycle: AccountCacheLifecycle());
    addTearDown(cold.dispose);
    final image = await cold
        .forAccount(account)
        .getFileFromCache(key, ignoreMemCache: true);
    expect(board?.item['name'], 'offline');
    expect(await image?.file.readAsBytes(), [42]);
    expect(File(p.join(support, database)).existsSync(), isFalse);

    await purgeLegacyBoardCache(account);

    expect(boardBucket.existsSync(), isFalse);
  });

  test(
    'Linux shared XDG data home is resolved without provider creation',
    () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final sharedDataHome = Directory(
        p.join(Directory.current.path, '.dart_tool', 'xdg-shared-$pid'),
      )..createSync(recursive: true);
      final fallback = Directory(
        p.join(Directory.current.path, '.dart_tool', 'xdg-fallback-$pid'),
      );
      addTearDown(() {
        if (sharedDataHome.existsSync()) {
          sharedDataHome.deleteSync(recursive: true);
        }
        if (fallback.existsSync()) fallback.deleteSync(recursive: true);
      });
      final realPlatform = cachePlatformName;
      final realDataHome = linuxXdgDataHomePath;
      final realRoots = cacheSharedTemporaryRoots;
      final realFallback = cacheFallbackDirectory;
      addTearDown(() {
        cachePlatformName = realPlatform;
        linuxXdgDataHomePath = realDataHome;
        cacheSharedTemporaryRoots = realRoots;
        cacheFallbackDirectory = realFallback;
      });
      cachePlatformName = () => 'linux';
      linuxXdgDataHomePath = () => sharedDataHome.path;
      cacheSharedTemporaryRoots = () => [sharedDataHome.path];
      cacheFallbackDirectory = (appName) async => fallback;

      var providerCalls = 0;
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'getApplicationSupportDirectory') {
          providerCalls++;
          final created = Directory(
            p.join(sharedDataHome.path, 'app.planka.planka_app'),
          )..createSync(recursive: true);
          return created.path;
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final support = await cacheSupportDirectory();

      expect(support.path, fallback.path);
      expect(providerCalls, 0);
      expect(
        Directory(
          p.join(sharedDataHome.path, 'app.planka.planka_app'),
        ).existsSync(),
        isFalse,
      );
    },
  );

  test(
    'a support link under shared XDG storage migrates cached boards to fallback',
    () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final sharedDataHome = Directory(p.join(pathFixtures.path, 'shared-xdg'))
        ..createSync(recursive: true);
      final target = Directory(p.join(pathFixtures.path, 'linked-target'))
        ..createSync();
      const account = 'https://planka.example#linked-target';
      const key = '$account-projects';
      final bucket = 'account-${sha256.convert(utf8.encode(account))}';
      final keyHash = sha256.convert(utf8.encode(key));
      final board = File(
        p.join(target.path, 'envelope_cache', bucket, '$keyHash.json'),
      )..createSync(recursive: true);
      board.writeAsStringSync(
        '{"item":{"id":"board-1","name":"private board"}}',
      );
      await Process.run('chmod', ['755', target.path]);
      await Process.run('chmod', ['644', board.path]);
      Link(
        p.join(sharedDataHome.path, 'app.planka.planka_app'),
      ).createSync(target.path);

      final realPlatform = cachePlatformName;
      final realDataHome = linuxXdgDataHomePath;
      final realRoots = cacheSharedTemporaryRoots;
      final realFallback = cacheFallbackDirectory;
      addTearDown(() {
        cachePlatformName = realPlatform;
        linuxXdgDataHomePath = realDataHome;
        cacheSharedTemporaryRoots = realRoots;
        cacheFallbackDirectory = realFallback;
      });
      cachePlatformName = () => 'linux';
      linuxXdgDataHomePath = () => sharedDataHome.path;
      cacheSharedTemporaryRoots = () => [sharedDataHome.path];
      final fallback = Directory(p.join(pathFixtures.path, 'private-fallback'));
      cacheFallbackDirectory = (appName) async {
        expect(appName, 'app.planka.planka_app');
        return fallback;
      };

      final cache = EnvelopeCache();
      final offline = await cache.get(key);
      expect(offline?.item['name'], 'private board');
      final support = await prepareCacheSupportDirectory();

      expect(support.path, fallback.path);
      expect(board.existsSync(), isFalse);
      expect(_mode(target.path), 0x1ED); // 0755 remains untouched
      expect(
        _mode(p.join(fallback.path, 'envelope_cache', bucket, '$keyHash.json')),
        0x180,
      ); // 0600
    },
  );

  test(
    'migration skips a support symlink that resolves to its fallback',
    () async {
      if (!Platform.isLinux) return;
      final home = Directory(p.join(pathFixtures.path, 'symlinked-home'))
        ..createSync();
      final dataHome = Directory(
        p.join(pathFixtures.path, 'group-writable-xdg'),
      )..createSync();
      await Process.run('chmod', ['775', dataHome.path]);
      final fallback = Directory(
        p.join(home.path, '.cache', 'app.planka.planka_app'),
      )..createSync(recursive: true);
      await Process.run('chmod', ['700', fallback.path]);
      const account = 'https://planka.example#same-cache-location';
      final board = File(
        p.join(
          fallback.path,
          'envelope_cache',
          'account-${sha256.convert(utf8.encode(account))}',
          'board.json',
        ),
      )..createSync(recursive: true);
      board.writeAsStringSync('active board');
      final images = Directory(
        p.join(fallback.path, 'planka-images-${'a' * 64}'),
      )..createSync();
      final image = File(p.join(images.path, 'image.bin'))
        ..writeAsStringSync('active image');
      final supportLink = Link(p.join(dataHome.path, 'app.planka.planka_app'))
        ..createSync(fallback.path);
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
        resetCachePermissionProcessStateForTesting();
      });
      TestWidgetsFlutterBinding.ensureInitialized();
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
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var providerCalls = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'getApplicationSupportDirectory') {
          providerCalls++;
          return supportLink.path;
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final location = await resolveCacheSupportLocation();

      expect(await location.matchesPath(fallback.path), isTrue);
      expect(providerCalls, 0);
      expect((await location.prepare()).path, fallback.path);

      final relaunched = await resolveCacheSupportLocation();
      await relaunched.prepare();
      expect(board.readAsStringSync(), 'active board');
      expect(image.readAsStringSync(), 'active image');
    },
  );

  test(
    'a writable XDG data home outside temporary roots selects a private fallback',
    () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final sharedDataHome = Directory(
        p.join(pathFixtures.path, 'world-writable-xdg'),
      )..createSync();
      await Process.run('chmod', ['777', sharedDataHome.path]);
      final realPlatform = cachePlatformName;
      final realDataHome = linuxXdgDataHomePath;
      final realRoots = cacheSharedTemporaryRoots;
      final realFallback = cacheFallbackDirectory;
      addTearDown(() {
        cachePlatformName = realPlatform;
        linuxXdgDataHomePath = realDataHome;
        cacheSharedTemporaryRoots = realRoots;
        cacheFallbackDirectory = realFallback;
      });
      cachePlatformName = () => 'linux';
      linuxXdgDataHomePath = () => sharedDataHome.path;
      cacheSharedTemporaryRoots = () => ['/tmp', '/var/tmp'];
      final fallback = Directory(p.join(pathFixtures.path, 'private-fallback'));
      cacheFallbackDirectory = (appName) async => fallback;
      var providerCalls = 0;
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'getApplicationSupportDirectory') {
          providerCalls++;
          return p.join(sharedDataHome.path, 'app.planka.planka_app');
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final support = await prepareCacheSupportDirectory();

      expect(support.path, fallback.path);
      expect(providerCalls, 0);
    },
  );

  test(
    'an unsafe empty fallback is logged before XDG support is selected',
    () async {
      if (!Platform.isLinux) return;
      resetCachePermissionProcessStateForTesting();
      addTearDown(resetCachePermissionProcessStateForTesting);
      TestWidgetsFlutterBinding.ensureInitialized();
      final home = Directory(p.join(pathFixtures.path, 'empty-fallback-home'))
        ..createSync();
      final dataHome = Directory(p.join(home.path, '.local', 'share'))
        ..createSync(recursive: true);
      final support = Directory(
        p.join(dataHome.path, 'app.planka.planka_app'),
      );
      final writableParent = Directory(
        p.join(pathFixtures.path, 'token=unsafe-fallback-secret'),
      )..createSync();
      await Process.run('chmod', ['777', writableParent.path]);
      final fallback = Directory(
        p.join(writableParent.path, 'app.planka.planka_app'),
      )..createSync();

      final realPlatform = cachePlatformName;
      final realDataHome = linuxXdgDataHomePath;
      final realHome = homeDirectory;
      final realFallback = cacheFallbackDirectory;
      addTearDown(() {
        cachePlatformName = realPlatform;
        linuxXdgDataHomePath = realDataHome;
        homeDirectory = realHome;
        cacheFallbackDirectory = realFallback;
      });
      cachePlatformName = () => 'linux';
      linuxXdgDataHomePath = () => dataHome.path;
      homeDirectory = () => home.path;
      cacheFallbackDirectory = (_) async => fallback;

      final messages = <String>[];
      final realDebugPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) messages.add(message);
      };
      addTearDown(() => debugPrint = realDebugPrint);
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        return call.method == 'getApplicationSupportDirectory'
            ? support.path
            : null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final location = await resolveCacheSupportLocation();

      expect(await location.matchesPath(support.path), isTrue);
      expect(
        messages,
        contains(contains('cache fallback rejected path=')),
      );
      expect(messages.join('\n'), isNot(contains('unsafe-fallback-secret')));
      expect(messages.join('\n'), contains('[REDACTED]'));

      final boards = Directory(p.join(fallback.path, 'envelope_cache'))
        ..createSync();
      File(p.join(boards.path, 'legacy.json')).writeAsStringSync('{}');
      final cache = AccountImageCacheManager();
      addTearDown(cache.dispose);
      await expectLater(
        cache.forAccount('fallback').getFileFromCache('offline'),
        throwsA(
          isA<CacheOperationException>().having(
            (error) => error.toString(),
            'fallback diagnostic',
            allOf(
              contains('writable by other users'),
              contains('[REDACTED]'),
              isNot(contains('unsafe-fallback-secret')),
            ),
          ),
        ),
      );
    },
  );

  test('a fallback below a writable parent is refused', () async {
    if (!Platform.isLinux) return;
    final sharedDataHome = Directory(p.join(pathFixtures.path, 'shared-xdg'))
      ..createSync(recursive: true);
    await Process.run('chmod', ['777', sharedDataHome.path]);
    final writableHome = Directory(p.join(pathFixtures.path, 'writable-home'))
      ..createSync();
    await Process.run('chmod', ['777', writableHome.path]);
    final realPlatform = cachePlatformName;
    final realDataHome = linuxXdgDataHomePath;
    final realFallback = cacheFallbackDirectory;
    addTearDown(() {
      cachePlatformName = realPlatform;
      linuxXdgDataHomePath = realDataHome;
      cacheFallbackDirectory = realFallback;
    });
    cachePlatformName = () => 'linux';
    linuxXdgDataHomePath = () => sharedDataHome.path;
    cacheFallbackDirectory = (appName) async =>
        Directory(p.join(writableHome.path, appName));

    await expectLater(
      resolveCacheSupportLocation(),
      throwsA(isA<CachePermissionException>()),
    );
  });

  group('Linux private group cache upgrades', () {
    var sharedGroup = false;

    setUp(() {
      if (!Platform.isLinux) return;
      sharedGroup = false;
      final realGroupProcess = cachePrimaryGroupProcess;
      final realNsswitch = cacheNsswitchConfiguration;
      addTearDown(() {
        cachePrimaryGroupProcess = realGroupProcess;
        cacheNsswitchConfiguration = realNsswitch;
        resetCachePermissionProcessStateForTesting();
      });
      resetCachePermissionProcessStateForTesting();
      cacheNsswitchConfiguration = () async => 'group: files\npasswd: files\n';
      cachePrimaryGroupProcess = (executable, arguments) async {
        final output = switch ((executable, arguments.first)) {
          ('id', '-gn') || ('stat', '-c') => 'private',
          ('id', '-u') => '1000',
          ('getent', 'group') => 'private:x:1000:${sharedGroup ? 'other' : ''}',
          ('getent', 'passwd') => 'user:x:1000:1000::/home/user:/bin/sh',
          _ => throw StateError('Unexpected group query'),
        };
        return ProcessResult(0, 0, output, '');
      };
    });

    test('a 0775 XDG support directory migrates offline boards', () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      const app = 'app.planka.planka_app';
      final support = Directory(p.join(linuxXdgDataHomePath()!, app))
        ..createSync(recursive: true);
      final fallback = await cacheFallbackDirectory(app);
      await fallback.create(recursive: true);
      expect((await Process.run('chmod', ['0700', fallback.path])).exitCode, 0);
      const key = 'https://planka.example#upgrade-projects';
      await EnvelopeCache(directory: support).put(
        key,
        Envelope.parse({
          'item': {'id': 'offline'},
        }),
      );
      final boards = Directory(p.join(support.path, 'envelope_cache'));
      expect(boards.existsSync(), isTrue);
      expect((await Process.run('chmod', ['0775', support.path])).exitCode, 0);
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        return call.method == 'getApplicationSupportDirectory'
            ? support.path
            : null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final offline = await EnvelopeCache().get(key);

      expect(offline?.item['id'], 'offline');
      expect(_mode(support.path), 0x1C0);
      expect(boards.existsSync(), isFalse);
      final migrated = Directory(p.join(fallback.path, 'envelope_cache'));
      expect(migrated.existsSync(), isTrue);
    });

    test('a 0775 legacy image directory is private before cleanup', () async {
      if (!Platform.isLinux) return;
      final images = Directory(p.join(root.path, 'planka-images-${'a' * 64}'))
        ..createSync();
      final image = File(p.join(images.path, 'image.bin'))
        ..writeAsStringSync('legacy');
      expect((await Process.run('chmod', ['1777', root.path])).exitCode, 0);
      expect((await Process.run('chmod', ['0775', images.path])).exitCode, 0);
      final realOwnership = cacheOwnershipProcess;
      addTearDown(() => cacheOwnershipProcess = realOwnership);
      int? modeAtChildCheck;
      cacheOwnershipProcess = (executable, arguments) {
        if (arguments.contains(image.path)) {
          modeAtChildCheck = _mode(images.path);
        }
        return realOwnership(executable, arguments);
      };

      await removeLegacyImageCache(root);

      expect(modeAtChildCheck, 0x1C0);
      expect(images.existsSync(), isFalse);
      expect(root.statSync().mode & 0x3FF, 0x3FF);
    });

    test('a shared group prevents repair of a 0775 image directory', () async {
      if (!Platform.isLinux) return;
      sharedGroup = true;
      final images = Directory(p.join(root.path, 'planka-images-${'b' * 64}'))
        ..createSync();
      final image = File(p.join(images.path, 'image.bin'))
        ..writeAsStringSync('keep');
      expect((await Process.run('chmod', ['0775', images.path])).exitCode, 0);

      await expectLater(
        removeLegacyImageCache(root),
        throwsA(isA<CachePurgeException>()),
      );
      expect(_mode(images.path), 0x1FD);
      expect(image.readAsStringSync(), 'keep');
    });

    test('cleanup never restricts a 0775 temporary parent', () async {
      if (!Platform.isLinux) return;
      final images = Directory(p.join(root.path, 'planka-images-${'c' * 64}'))
        ..createSync();
      expect((await Process.run('chmod', ['0775', root.path])).exitCode, 0);

      await expectLater(
        removeLegacyImageCache(root),
        throwsA(isA<CachePurgeException>()),
      );
      expect(_mode(root.path), 0x1FD);
      expect(images.existsSync(), isTrue);
    });
  });

  test(
    'a group-writable home owned by the primary group keeps offline cache available',
    () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final home = Directory(
        p.join(pathFixtures.path, 'primary-group-home'),
      )..createSync();
      await Process.run('chmod', ['775', home.path]);
      final dataHome = Directory(p.join(home.path, '.local', 'share'))
        ..createSync(recursive: true);
      final support = Directory(
        p.join(dataHome.path, 'app.planka.planka_app'),
      );
      final fallback = Directory(
        p.join(pathFixtures.path, 'primary-group-fallback'),
      );
      final realPlatform = cachePlatformName;
      final realDataHome = linuxXdgDataHomePath;
      final realHome = homeDirectory;
      final realFallback = cacheFallbackDirectory;
      final realGroupProcess = cachePrimaryGroupProcess;
      final realNsswitchConfiguration = cacheNsswitchConfiguration;
      addTearDown(() {
        cachePlatformName = realPlatform;
        linuxXdgDataHomePath = realDataHome;
        homeDirectory = realHome;
        cacheFallbackDirectory = realFallback;
        cachePrimaryGroupProcess = realGroupProcess;
        cacheNsswitchConfiguration = realNsswitchConfiguration;
        resetCachePermissionProcessStateForTesting();
      });
      cachePlatformName = () => 'linux';
      linuxXdgDataHomePath = () => dataHome.path;
      homeDirectory = () => home.path;
      cacheFallbackDirectory = (_) async => fallback;
      cacheNsswitchConfiguration = () async =>
          'passwd: files\ngroup: files\n';
      cachePrimaryGroupProcess = (executable, arguments) async {
        if (executable == 'id') {
          return ProcessResult(
            0,
            0,
            arguments.single == '-gn' ? 'primary-group\n' : '1000\n',
            '',
          );
        }
        if (executable == 'stat') {
          expect(arguments.take(2), ['-c', '%G']);
          final group = arguments.last == home.path
              ? 'primary-group'
              : 'other-group';
          return ProcessResult(0, 0, '$group\n', '');
        }
        expect(executable, 'getent');
        if (arguments.single == 'group') {
          return ProcessResult(0, 0, 'primary-group:x:1000:\n', '');
        }
        expect(arguments, ['passwd']);
        return ProcessResult(
          0,
          0,
          'cache-user:x:1000:1000::/home/cache-user:/bin/sh\n',
          '',
        );
      };
      resetCachePermissionProcessStateForTesting();
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        return call.method == 'getApplicationSupportDirectory'
            ? support.path
            : null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      const key = 'offline-board';
      final seed = EnvelopeCache(directory: support);
      await seed.put(
        key,
        Envelope.parse({
          'item': {'id': '1', 'name': 'offline'},
        }),
      );

      final resolved = await prepareCacheSupportDirectory();
      final reader = EnvelopeCache();

      expect(resolved.path, support.path);
      expect((await reader.get(key))?.item['name'], 'offline');
    },
  );

  test(
    'a group-writable home shared by another account uses a private fallback',
    () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final home = Directory(
        p.join(
          pathFixtures.path,
          'shared-primary-group-home',
          'token=group-private-canary',
        ),
      )..createSync(recursive: true);
      await Process.run('chmod', ['775', home.path]);
      final dataHome = Directory(p.join(home.path, '.local', 'share'))
        ..createSync(recursive: true);
      final support = Directory(
        p.join(dataHome.path, 'app.planka.planka_app'),
      );
      final fallback = Directory(
        p.join(pathFixtures.path, 'shared-primary-group-fallback'),
      );
      final realPlatform = cachePlatformName;
      final realDataHome = linuxXdgDataHomePath;
      final realHome = homeDirectory;
      final realFallback = cacheFallbackDirectory;
      final realGroupProcess = cachePrimaryGroupProcess;
      final realNsswitchConfiguration = cacheNsswitchConfiguration;
      addTearDown(() {
        cachePlatformName = realPlatform;
        linuxXdgDataHomePath = realDataHome;
        homeDirectory = realHome;
        cacheFallbackDirectory = realFallback;
        cachePrimaryGroupProcess = realGroupProcess;
        cacheNsswitchConfiguration = realNsswitchConfiguration;
        resetCachePermissionProcessStateForTesting();
      });
      cachePlatformName = () => 'linux';
      linuxXdgDataHomePath = () => dataHome.path;
      homeDirectory = () => home.path;
      cacheFallbackDirectory = (_) async => fallback;
      cacheNsswitchConfiguration = () async =>
          'passwd: files\ngroup: files\n';
      final messages = <String>[];
      final realDebugPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) messages.add(message);
      };
      addTearDown(() => debugPrint = realDebugPrint);
      cachePrimaryGroupProcess = (executable, arguments) async {
        if (executable == 'id') {
          return ProcessResult(
            0,
            0,
            arguments.single == '-gn' ? 'primary-group\n' : '1000\n',
            '',
          );
        }
        if (executable == 'stat') {
          final group = arguments.last == home.path
              ? 'primary-group'
              : 'other-group';
          return ProcessResult(0, 0, '$group\n', '');
        }
        if (arguments.single == 'group') {
          return ProcessResult(0, 0, 'primary-group:x:1000:\n', '');
        }
        expect(arguments, ['passwd']);
        return ProcessResult(
          0,
          0,
          'cache-user:x:1000:1000::/home/cache-user:/bin/sh\n'
              'other-user:x:1001:1000::/home/other-user:/bin/sh\n',
          '',
        );
      };
      resetCachePermissionProcessStateForTesting();
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        return call.method == 'getApplicationSupportDirectory'
            ? support.path
            : null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final resolved = await prepareCacheSupportDirectory();

      expect(resolved.path, fallback.path);
      expect(support.existsSync(), isFalse);
      expect(
        messages,
        contains(
          contains('another account uses the same primary group'),
        ),
      );
      expect(messages.join('\n'), isNot(contains('group-private-canary')));
      expect(messages.join('\n'), contains('[REDACTED]'));
    },
  );

  test(
    'a non-enumerable NSS source makes a group-writable home unsafe',
    () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final home = Directory(
        p.join(pathFixtures.path, 'non-enumerable-group-home'),
      )..createSync();
      await Process.run('chmod', ['775', home.path]);
      final dataHome = Directory(p.join(home.path, '.local', 'share'))
        ..createSync(recursive: true);
      final support = Directory(
        p.join(dataHome.path, 'app.planka.planka_app'),
      );
      final fallback = Directory(
        p.join(pathFixtures.path, 'non-enumerable-group-fallback'),
      );
      final realPlatform = cachePlatformName;
      final realDataHome = linuxXdgDataHomePath;
      final realHome = homeDirectory;
      final realFallback = cacheFallbackDirectory;
      final realGroupProcess = cachePrimaryGroupProcess;
      final realNsswitchConfiguration = cacheNsswitchConfiguration;
      addTearDown(() {
        cachePlatformName = realPlatform;
        linuxXdgDataHomePath = realDataHome;
        homeDirectory = realHome;
        cacheFallbackDirectory = realFallback;
        cachePrimaryGroupProcess = realGroupProcess;
        cacheNsswitchConfiguration = realNsswitchConfiguration;
        resetCachePermissionProcessStateForTesting();
      });
      cachePlatformName = () => 'linux';
      linuxXdgDataHomePath = () => dataHome.path;
      homeDirectory = () => home.path;
      cacheFallbackDirectory = (_) async => fallback;
      cacheNsswitchConfiguration = () async =>
          'passwd: files sss\ngroup: files sss\n';
      var getentCalls = 0;
      cachePrimaryGroupProcess = (executable, arguments) async {
        if (executable == 'id') {
          return ProcessResult(
            0,
            0,
            arguments.single == '-gn' ? 'primary-group\n' : '1000\n',
            '',
          );
        }
        if (executable == 'stat') {
          final group = arguments.last == home.path
              ? 'primary-group'
              : 'other-group';
          return ProcessResult(0, 0, '$group\n', '');
        }
        getentCalls++;
        if (arguments.single == 'group') {
          return ProcessResult(0, 0, 'primary-group:x:1000:\n', '');
        }
        expect(arguments, ['passwd']);
        return ProcessResult(
          0,
          0,
          'cache-user:x:1000:1000::/home/cache-user:/bin/sh\n',
          '',
        );
      };
      resetCachePermissionProcessStateForTesting();
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        return call.method == 'getApplicationSupportDirectory'
            ? support.path
            : null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final resolved = await prepareCacheSupportDirectory();

      expect(resolved.path, fallback.path);
      expect(support.existsSync(), isFalse);
      expect(getentCalls, 0);
    },
  );

  test(
    'legacy board purge removes only matching interrupted write copies',
    () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final support = Directory(
        p.join(pathFixtures.path, 'purge-temp-support'),
      )..createSync(recursive: true);
      final fallback = Directory(
        p.join(pathFixtures.path, 'purge-temp-fallback'),
      )..createSync(recursive: true);
      final dataHome = Directory(
        p.join(pathFixtures.path, 'purge-temp-xdg'),
      )..createSync(recursive: true);

      final realPlatform = cachePlatformName;
      final realDataHome = linuxXdgDataHomePath;
      final realHome = homeDirectory;
      final realFallback = cacheFallbackDirectory;
      addTearDown(() {
        cachePlatformName = realPlatform;
        linuxXdgDataHomePath = realDataHome;
        homeDirectory = realHome;
        cacheFallbackDirectory = realFallback;
        resetCachePermissionProcessStateForTesting();
      });
      cachePlatformName = () => 'linux';
      linuxXdgDataHomePath = () => dataHome.path;
      homeDirectory = () => pathFixtures.path;
      cacheFallbackDirectory = (_) async => fallback;
      resetCachePermissionProcessStateForTesting();

      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        return call.method == 'getApplicationSupportDirectory'
            ? support.path
            : null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      const accountA = 'A';
      const accountB = 'B';
      final temporaryFiles = <String, List<File>>{accountA: [], accountB: []};
      final check = permissionCheckObserver;
      final cleanup = temporaryFileDelete;
      addTearDown(() {
        permissionCheckObserver = check;
        temporaryFileDelete = cleanup;
      });
      final interrupted = <File>[];
      permissionCheckObserver = (path) {
        if (path.endsWith('.tmp')) {
          throw FileSystemException('copy interrupted');
        }
      };
      temporaryFileDelete = (file) async {
        interrupted.add(file);
        throw FileSystemException('cleanup interrupted');
      };
      for (final cacheRoot in [support, fallback]) {
        final boardRoot = Directory(p.join(cacheRoot.path, 'envelope_cache'))
          ..createSync();
        for (final account in [accountA, accountB]) {
          final encodedKey = base64Url.encode(
            utf8.encode('$account-projects'),
          );
          final copy = File(
            p.join(boardRoot.path, '$encodedKey.json.123456789.42.tmp'),
          )..writeAsStringSync('board for $account');
          temporaryFiles[account]!.add(copy);
          final scopedCopy = File(
            p.join(
              boardRoot.path,
              '.account-${sha256.convert(utf8.encode(account))}.'
                  '123456789.42.tmp',
            ),
          )..writeAsStringSync('scoped board write for $account');
          temporaryFiles[account]!.add(scopedCopy);
          for (final target in [copy, scopedCopy]) {
            await expectLater(
              writeCacheBytes(target, target.readAsBytesSync()),
              throwsA(isA<FileSystemException>()),
            );
            temporaryFiles[account]!.add(interrupted.last);
            // Copies left by older builds already have two suffixes.
            temporaryFiles[account]!.add(
              File('${target.path}.456.8.tmp')..writeAsStringSync('old copy'),
            );
          }
        }
      }
      permissionCheckObserver = check;
      temporaryFileDelete = cleanup;

      await purgeLegacyBoardCache(accountA);

      expect(
        temporaryFiles[accountA]!.every((file) => !file.existsSync()),
        isTrue,
      );
      expect(
        temporaryFiles[accountB]!.every((file) => file.existsSync()),
        isTrue,
      );
      for (final file in interrupted) {
        expect('.tmp'.allMatches(p.basename(file.path)), hasLength(1));
      }
    },
  );

  test(
    'shared migration supports a maximum-length legacy board filename',
    () async {
      if (!posix) return;
      resetCachePermissionProcessStateForTesting();
      addTearDown(resetCachePermissionProcessStateForTesting);
      final privateRoot = Directory(
        p.join(
          Directory.current.path,
          '.dart_tool',
          'cache-long-key-$pid',
        ),
      )..createSync(recursive: true);
      final sharedTemporaryRoot = Directory(
        p.join(privateRoot.path, 'shared-temporary'),
      )..createSync();
      final shared = Directory(
        p.join(sharedTemporaryRoot.path, 'shared-support'),
      )..createSync();
      addTearDown(() => privateRoot.delete(recursive: true));
      final realSharedRoots = cacheSharedTemporaryRoots;
      addTearDown(() => cacheSharedTemporaryRoots = realSharedRoots);
      cacheSharedTemporaryRoots = () => [
        ...realSharedRoots(),
        sharedTemporaryRoot.path,
      ];
      const account = 'https://planka.example#longlegacy';
      final suffix =
          '-board-${List.filled(180 - account.length - 7, 'x').join()}';
      final key = '$account$suffix';
      expect(utf8.encode(key), hasLength(180));
      final encodedKey = base64Url.encode(utf8.encode(key));
      expect(utf8.encode('$encodedKey.json'), hasLength(245));
      final boardRoot = Directory(p.join(shared.path, 'envelope_cache'))
        ..createSync();
      final boardContents = jsonEncode({
        'item': {'id': 'long-board', 'name': 'offline'},
      });
      final source = File(p.join(boardRoot.path, '$encodedKey.json'))
        ..writeAsStringSync(boardContents);

      TestWidgetsFlutterBinding.ensureInitialized();
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        return switch (call.method) {
          'getApplicationSupportDirectory' => shared.path,
          _ => null,
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final realFallback = cacheFallbackDirectory;
      addTearDown(() => cacheFallbackDirectory = realFallback);
      final fallback = Directory(p.join(privateRoot.path, 'private-long-key'));
      cacheFallbackDirectory = (_) async => fallback;

      expect((await prepareCacheSupportDirectory()).path, fallback.path);

      final migrated = File(
        p.join(fallback.path, 'envelope_cache', '$encodedKey.json'),
      );
      expect(source.existsSync(), isFalse);
      expect(migrated.readAsStringSync(), boardContents);
      expect((await EnvelopeCache().get(key))?.item['name'], 'offline');
    },
  );

  test('legacy board purge logs every failed entry', () async {
    if (!Platform.isLinux) return;
    TestWidgetsFlutterBinding.ensureInitialized();
    const account = 'https://planka.example#board-purge-logging';
    final support = Directory(
      p.join(
        pathFixtures.path,
        'shared-root',
        'token=legacysecret',
        'board-purge-support',
      ),
    )..createSync(recursive: true);
    final boardRoot = Directory(p.join(support.path, 'envelope_cache'))
      ..createSync();
    final bucket = Directory(
      p.join(boardRoot.path, 'account-${sha256.convert(utf8.encode(account))}'),
    )..createSync();
    final legacyKey = '$account-projects';
    final encodedKey = base64Url.encode(utf8.encode(legacyKey));
    final legacyFile = File(p.join(boardRoot.path, '$encodedKey.json'))
      ..writeAsStringSync('{}');
    final malformedFile = File(p.join(boardRoot.path, 'invalid-!name.json'))
      ..writeAsStringSync('{}');
    final realPlatform = cachePlatformName;
    addTearDown(() => cachePlatformName = realPlatform);
    cachePlatformName = () => 'linux';
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      return call.method == 'getApplicationSupportDirectory'
          ? support.path
          : null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await resolveCacheSupportLocation();

    final realDelete = legacySharedCacheEntryDelete;
    addTearDown(() => legacySharedCacheEntryDelete = realDelete);
    legacySharedCacheEntryDelete = (path) async {
      if (p.equals(path, bucket.path) || p.equals(path, legacyFile.path)) {
        throw FileSystemException('delete denied', path);
      }
      await realDelete(path);
    };
    final messages = <String>[];
    final realDebugPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) messages.add(message);
    };
    addTearDown(() => debugPrint = realDebugPrint);

    await expectLater(
      purgeLegacyBoardCache(account),
      throwsA(isA<FileSystemException>()),
    );

    final failures = messages.where(
      (message) => message.startsWith('legacy board cache entry not removed'),
    );
    expect(failures, hasLength(2));
    expect(failures.join('\n'), contains('[REDACTED]'));
    expect(failures.join('\n'), isNot(contains('legacysecret')));
    expect(failures.toSet(), hasLength(2));
    expect(
      messages,
      contains(contains('legacy board cache filename could not be decoded')),
    );
    expect(messages.join('\n'), contains(p.basename(malformedFile.path)));
  });

  test(
    'purging accounts skips a missing fallback under writable .cache',
    () async {
    if (!Platform.isLinux) return;
    TestWidgetsFlutterBinding.ensureInitialized();
    final home = Directory(p.join(pathFixtures.path, 'writable-cache-home'))
      ..createSync();
    final cacheHome = Directory(p.join(home.path, '.cache'))..createSync();
    await Process.run('chmod', ['775', cacheHome.path]);
    final dataHome = Directory(p.join(pathFixtures.path, 'private-xdg'))
      ..createSync();
    await Process.run('chmod', ['755', dataHome.path]);
    final support = Directory(p.join(dataHome.path, 'app.planka.planka_app'));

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
    cacheFallbackDirectory = defaultFallbackDirectory;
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
      return call.method == 'getApplicationSupportDirectory'
          ? support.path
          : null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final cache = EnvelopeCache();
    await expectLater(cache.purgeAccount('account-removal'), completes);
    await expectLater(purgeLegacyBoardCache('account-removal'), completes);
    final images = AccountImageCacheManager();
    await expectLater(images.purgeAccount('account-removal'), completes);
    await images.dispose();
    },
  );

  test(
    'offline board and image survive an unowned registry parent',
    () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final support = Directory(
        p.join(linuxXdgDataHomePath()!, 'app.planka.planka_app'),
      )..createSync(recursive: true);
      final dataRoot = p.join(pathFixtures.path, '.local', 'share');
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
      final realOwnership = cacheOwnershipProcess;
      final realDebugPrint = debugPrint;
      addTearDown(() {
        messenger.setMockMethodCallHandler(channel, null);
        cacheOwnershipProcess = realOwnership;
        debugPrint = realDebugPrint;
        resetCachePermissionProcessStateForTesting();
      });
      resetCachePermissionProcessStateForTesting();
      const account = 'https://planka.example#registry';
      const boardKey = '$account-projects';
      const url = 'https://planka.example/media/registry.png';
      final imageKey = plankaImageCacheKey(account, url);
      final lifecycle = AccountCacheLifecycle();
      await EnvelopeCache(lifecycle: lifecycle).put(
        boardKey,
        Envelope.parse({
          'item': {'id': 'board-1', 'name': 'offline board'},
        }),
      );
      final seed = AccountImageCacheManager(lifecycle: lifecycle);
      await seed
          .forAccount(account)
          .putFile(url, Uint8List.fromList([42]), key: imageKey);
      await seed.dispose();
      final registry = Directory(
        p.join(dataRoot, '.planka-cache-support-roots'),
      );
      expect(registry.listSync(), hasLength(1));

      resetCachePermissionProcessStateForTesting();
      final uid = (await Process.run('id', ['-u'])).stdout.toString().trim();
      final foreignUid = uid == '0' ? '1' : '0';
      cacheOwnershipProcess = (executable, arguments) async {
        if (executable == 'stat' && arguments.contains(dataRoot)) {
          return ProcessResult(0, 0, '$foreignUid\n', '');
        }
        return realOwnership(executable, arguments);
      };
      final messages = <String>[];
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) messages.add(message);
      };
      final restarted = AccountCacheLifecycle();
      final board = await EnvelopeCache(lifecycle: restarted).get(boardKey);
      final images = AccountImageCacheManager(lifecycle: restarted);
      addTearDown(images.dispose);
      final image = await images
          .forAccount(account)
          .getFileFromCache(imageKey, ignoreMemCache: true);
      expect(board?.item['name'], 'offline board');
      expect(await image?.file.readAsBytes(), [42]);
      expect(
        messages,
        contains(startsWith('cache support root could not be recorded')),
      );
      await expectLater(
        cacheSupportDirectoriesForPurge(),
        throwsA(isA<CachePermissionFailure>()),
      );
    },
  );

  test(
    'purging rejects a recorded support root under a writable registry parent',
    () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final home = Directory(
        p.join(pathFixtures.path, 'recorded-root-writable-cache-home'),
      )..createSync();
      final dataHome = Directory(
        p.join(pathFixtures.path, 'recorded-root-private-xdg'),
      )..createSync();
      final replacementDataHome = Directory(
        p.join(pathFixtures.path, 'recorded-root-replacement-xdg'),
      )..createSync();
      final support = Directory(
        p.join(dataHome.path, 'app.planka.planka_app'),
      );
      var activeSupport = support;
      final temporary = Directory(
        p.join(pathFixtures.path, 'recorded-root-temporary'),
      )..createSync();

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
        resetCachePermissionProcessStateForTesting();
      });
      cachePlatformName = () => 'linux';
      linuxXdgDataHomePath = () => dataHome.path;
      homeDirectory = () => home.path;
      cacheFallbackDirectory = defaultFallbackDirectory;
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
          'getApplicationSupportDirectory' => activeSupport.path,
          'getTemporaryDirectory' => temporary.path,
          _ => null,
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      expect((await prepareCacheSupportDirectory()).path, support.path);
      final registryParent = Directory(p.join(home.path, '.local', 'share'));
      final registry = Directory(
        p.join(registryParent.path, '.planka-cache-support-roots'),
      );
      expect(registry.existsSync(), isTrue);
      expect(registry.listSync(), isNotEmpty);

      await Process.run('chmod', ['775', registryParent.path]);
      linuxXdgDataHomePath = () => replacementDataHome.path;
      activeSupport = Directory(
        p.join(replacementDataHome.path, 'app.planka.planka_app'),
      );
      resetCachePermissionProcessStateForTesting();

      await expectLater(
        cacheSupportDirectoriesForPurge(),
        throwsA(isA<CachePermissionFailure>()),
      );
    },
  );

  test(
    'account purge fails closed when a recorded root is no longer private',
    () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final home = Directory(
        p.join(pathFixtures.path, 'recorded-root-unsafe-target-home'),
      )..createSync();
      final dataHome = Directory(
        p.join(pathFixtures.path, 'recorded-root-unsafe-target-xdg'),
      )..createSync();
      final support = Directory(
        p.join(dataHome.path, 'app.planka.planka_app'),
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
        resetCachePermissionProcessStateForTesting();
      });
      cachePlatformName = () => 'linux';
      linuxXdgDataHomePath = () => dataHome.path;
      homeDirectory = () => home.path;
      cacheFallbackDirectory = defaultFallbackDirectory;
      cachePrimaryGroupProcess = (executable, _) async => ProcessResult(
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
        return call.method == 'getApplicationSupportDirectory'
            ? support.path
            : null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      expect((await prepareCacheSupportDirectory()).path, support.path);
      final account = 'https://planka.example#unsafe-recorded-root';
      final board = File(
        p.join(
          support.path,
          'envelope_cache',
          'account-${sha256.convert(utf8.encode(account))}',
          'board.json',
        ),
      )..createSync(recursive: true);
      board.writeAsStringSync('offline');
      await Process.run('chmod', ['770', support.path]);

      await expectLater(
        EnvelopeCache().purgeAccount(account),
        throwsA(isA<CachePurgeException>()),
      );

      expect(board.existsSync(), isTrue);
      expect(board.readAsStringSync(), 'offline');
    },
  );

  test(
    'untracked XDG support keeps offline data purgeable after a switch',
    () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final home = Directory(
        p.join(pathFixtures.path, 'unavailable-root-registry-home'),
      )..createSync();
      final registryParent = Directory(
        p.join(home.path, '.local', 'share'),
      )..createSync(recursive: true);
      await Process.run('chmod', ['775', registryParent.path]);
      final firstDataHome = Directory(
        p.join(pathFixtures.path, 'unavailable-root-first-xdg'),
      )..createSync();
      final secondDataHome = Directory(
        p.join(pathFixtures.path, 'unavailable-root-second-xdg'),
      )..createSync();
      final firstSupport = Directory(
        p.join(firstDataHome.path, 'app.planka.planka_app'),
      );
      var activeSupport = firstSupport;
      final temporary = Directory(
        p.join(pathFixtures.path, 'unavailable-root-temporary'),
      )..createSync();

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
        resetCachePermissionProcessStateForTesting();
      });
      cachePlatformName = () => 'linux';
      linuxXdgDataHomePath = () => firstDataHome.path;
      homeDirectory = () => home.path;
      cacheFallbackDirectory = defaultFallbackDirectory;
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
          'getApplicationSupportDirectory' => activeSupport.path,
          'getTemporaryDirectory' => temporary.path,
          _ => null,
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final fallback = await cacheFallbackDirectory('app.planka.planka_app');
      const accountA = 'https://planka.example#existing';
      const accountB = 'https://planka.example#untracked';
      const url = 'https://planka.example/media/offline.png';

      Future<void> cacheAccount(String account, {Directory? seedRoot}) async {
        final lifecycle = AccountCacheLifecycle();
        await EnvelopeCache(directory: seedRoot, lifecycle: lifecycle).put(
          '$account-projects',
          Envelope.parse({
            'item': {'id': account, 'name': 'offline $account'},
          }),
        );
        final images = AccountImageCacheManager(
          lifecycle: lifecycle,
          cacheLocation: seedRoot == null
              ? null
              : () async => CacheSupportLocation.forTestOverride(seedRoot),
        );
        await images.forAccount(account).putFile(
          url,
          Uint8List.fromList(utf8.encode(account)),
          key: plankaImageCacheKey(account, url),
        );
        await images.dispose();
      }

      Future<void> expectOffline(String account) async {
        final lifecycle = AccountCacheLifecycle();
        final board = await EnvelopeCache(
          lifecycle: lifecycle,
        ).get('$account-projects');
        expect(board?.item['name'], 'offline $account');
        final images = AccountImageCacheManager(lifecycle: lifecycle);
        final image = await images.forAccount(account).getFileFromCache(
          plankaImageCacheKey(account, url),
          ignoreMemCache: true,
        );
        expect(await image?.file.readAsString(), account);
        await images.dispose();
      }

      void expectCache(Directory base, String account, bool present) {
        final hash = sha256.convert(utf8.encode(account));
        final bucket = Directory(
          p.join(base.path, 'envelope_cache', 'account-$hash'),
        );
        final namespace = Directory(p.join(base.path, 'planka-images-$hash'));
        expect(bucket.existsSync(), present, reason: bucket.path);
        expect(namespace.existsSync(), present, reason: namespace.path);
        expect(File('${namespace.path}.json').existsSync(), present);
      }

      Future<void> purgeAccount(String account) async {
        final lifecycle = AccountCacheLifecycle();
        await EnvelopeCache(lifecycle: lifecycle).purgeAccount(account);
        final images = AccountImageCacheManager(lifecycle: lifecycle);
        await images.purgeAccount(account);
        await images.dispose();
        for (final base in [firstSupport, activeSupport, fallback]) {
          expectCache(base, account, false);
        }
      }

      await cacheAccount(accountA, seedRoot: firstSupport);
      expectCache(firstSupport, accountA, true);
      final index =
          'planka-images-${sha256.convert(utf8.encode(accountA))}.json';
      final siblings = ['$index.corrupt-123455', '$index.123456.7.tmp'];
      for (final name in siblings) {
        File(p.join(firstSupport.path, name)).writeAsStringSync('old index');
      }
      final sourceIndex = File(p.join(firstSupport.path, index));
      final copiedIndex = File(p.join(fallback.path, index));
      final realDelete = legacySharedCacheEntryDelete;
      addTearDown(() => legacySharedCacheEntryDelete = realDelete);
      legacySharedCacheEntryDelete = (path) async {
        if (path == sourceIndex.path) {
          throw FileSystemException('source index busy', path);
        }
        await realDelete(path);
      };
      resetCachePermissionProcessStateForTesting();
      await expectOffline(accountA);
      await cacheAccount(accountB);
      expectCache(firstSupport, accountB, false);
      expectCache(fallback, accountB, true);

      linuxXdgDataHomePath = () => secondDataHome.path;
      activeSupport = Directory(
        p.join(secondDataHome.path, 'app.planka.planka_app'),
      );
      legacySharedCacheEntryDelete = realDelete;
      resetCachePermissionProcessStateForTesting();
      // The provider and the prepared location can name the same registry.
      final alias = Link(p.join(home.path, 'fallback-link'))
        ..createSync(fallback.path);
      cacheFallbackDirectory = (_) async => Directory(alias.path);
      expect((await prepareCacheSupportDirectory()).path, fallback.path);
      await expectOffline(accountB);
      await purgeAccount(accountB);
      expect(
        await EnvelopeCache(
          lifecycle: AccountCacheLifecycle(),
        ).get('$accountB-projects'),
        isNull,
      );
      await expectOffline(accountA);
      expect(sourceIndex.existsSync(), isTrue);
      expect(copiedIndex.existsSync(), isTrue);
      final pending = Directory(
        p.join(fallback.path, '.planka-pending-cache-moves'),
      );
      final record = pending.listSync().whereType<File>().single;
      expect(_mode(pending.path), 0x1C0);
      expect(_mode(record.path), 0x180);
      final contents = record.readAsStringSync();
      record.writeAsStringSync('$contents ');
      await expectLater(
        cacheSupportDirectoriesForPurge(),
        throwsA(isA<CachePermissionFailure>()),
      );
      record.writeAsStringSync(contents);
      for (final name in siblings) {
        expect(File(p.join(firstSupport.path, name)).existsSync(), isFalse);
        final migrated = File(p.join(fallback.path, name));
        expect(migrated.readAsStringSync(), 'old index');
        expect(_mode(migrated.path), 0x180);
      }
      await purgeAccount(accountA);
      expect(record.existsSync(), isFalse);
      for (final base in [firstSupport, activeSupport, fallback]) {
        for (final name in siblings) {
          final file = File(p.join(base.path, name));
          expect(file.existsSync(), isFalse, reason: file.path);
        }
      }
      expect(activeSupport.existsSync(), isFalse);
    },
  );

  test('group-writable support uses the default fallback', () async {
    if (!Platform.isLinux) return;
    final home = Directory(p.join(pathFixtures.path, 'group-writable-home'))
      ..createSync();
    await Process.run('chmod', ['755', home.path]);
    final dataHome = Directory(p.join(home.path, '.local', 'share'))
      ..createSync(recursive: true);
    await Process.run('chmod', ['775', dataHome.path]);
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
      resetCachePermissionProcessStateForTesting();
    });
    TestWidgetsFlutterBinding.ensureInitialized();
    resetCachePermissionProcessStateForTesting();
    cachePlatformName = () => 'linux';
    linuxXdgDataHomePath = () => dataHome.path;
    homeDirectory = () => home.path;
    cacheFallbackDirectory = defaultFallbackDirectory;
    cachePrimaryGroupProcess = (executable, arguments) async =>
        ProcessResult(
          0,
          0,
          executable == 'id' ? 'primary-group\n' : 'other-group\n',
          '',
        );
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var providerCalls = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getApplicationSupportDirectory') {
        providerCalls++;
        return p.join(dataHome.path, 'app.planka.planka_app');
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final location = await resolveCacheSupportLocation();

    final fallbackPath = p.join(home.path, '.cache', 'app.planka.planka_app');
    expect(await location.matchesPath(fallbackPath), isTrue);
    expect(providerCalls, 0);

    const accountA = 'https://planka.example#group-writable-A';
    const accountB = 'https://planka.example#group-writable-B';
    const imageUrlA = 'https://planka.example/media/group-writable-A.png';
    const imageUrlB = 'https://planka.example/media/group-writable-B.png';
    const boardKeyA = '$accountA-projects';
    const boardKeyB = '$accountB-projects';
    final imageKeyA = plankaImageCacheKey(accountA, imageUrlA);
    final imageKeyB = plankaImageCacheKey(accountB, imageUrlB);
    final lifecycle = AccountCacheLifecycle();
    final boards = EnvelopeCache(lifecycle: lifecycle);
    await boards.put(
      boardKeyA,
      Envelope.parse({
        'item': {'id': 'group-A', 'name': 'account A'},
      }),
    );
    await boards.put(
      boardKeyB,
      Envelope.parse({
        'item': {'id': 'group-B', 'name': 'account B'},
      }),
    );
    final images = AccountImageCacheManager(lifecycle: lifecycle);
    final cachedImageA = await images
        .forAccount(accountA)
        .putFile(
          imageUrlA,
          Uint8List.fromList('image A'.codeUnits),
          key: imageKeyA,
        );
    final cachedImageB = await images
        .forAccount(accountB)
        .putFile(
          imageUrlB,
          Uint8List.fromList('image B'.codeUnits),
          key: imageKeyB,
        );
    await images.dispose();

    final support = Directory(fallbackPath);
    File boardFile(String account, String key) => File(
      p.join(
        support.path,
        'envelope_cache',
        'account-${sha256.convert(utf8.encode(account))}',
        '${sha256.convert(utf8.encode(key))}.json',
      ),
    );
    expect(boardFile(accountA, boardKeyA).existsSync(), isTrue);
    expect(boardFile(accountB, boardKeyB).existsSync(), isTrue);
    expect(cachedImageA.existsSync(), isTrue);
    expect(cachedImageB.existsSync(), isTrue);
    expect(
      Directory(p.join(dataHome.path, '.planka-cache-support-roots'))
          .existsSync(),
      isFalse,
    );

    resetCachePermissionProcessStateForTesting();
    await EnvelopeCache(lifecycle: AccountCacheLifecycle()).purgeAccount(
      accountA,
    );
    final removingImages = AccountImageCacheManager(
      lifecycle: AccountCacheLifecycle(),
    );
    await removingImages.purgeAccount(accountA);
    await removingImages.dispose();

    expect(boardFile(accountA, boardKeyA).existsSync(), isFalse);
    expect(boardFile(accountB, boardKeyB).existsSync(), isTrue);
    expect(cachedImageA.existsSync(), isFalse);
    expect(cachedImageB.existsSync(), isTrue);
    final coldBoards = EnvelopeCache(lifecycle: AccountCacheLifecycle());
    expect(await coldBoards.get(boardKeyA), isNull);
    expect((await coldBoards.get(boardKeyB))?.item['name'], 'account B');
    final coldImages = AccountImageCacheManager(
      lifecycle: AccountCacheLifecycle(),
    );
    expect(
      await coldImages
          .forAccount(accountA)
          .getFileFromCache(imageKeyA, ignoreMemCache: true),
      isNull,
    );
    final restoredB = await coldImages
        .forAccount(accountB)
        .getFileFromCache(imageKeyB, ignoreMemCache: true);
    expect(restoredB, isNotNull);
    expect(await restoredB!.file.readAsString(), 'image B');
    await coldImages.dispose();
  });

  test('a platform without owner-only caches writes without chmod', () async {
    final realPlatform = cachePlatformName;
    addTearDown(() => cachePlatformName = realPlatform);
    cachePlatformName = () => 'ios';
    final realChmod = chmodProcess;
    addTearDown(() => chmodProcess = realChmod);
    var chmods = 0;
    chmodProcess = (executable, arguments) async {
      chmods++;
      return ProcessResult(0, 1, '', 'unexpected chmod');
    };
    final file = File(p.join(root.path, 'entry.json'));

    await writeCacheFile(file, '{"ok":true}');

    expect(file.readAsStringSync(), '{"ok":true}');
    expect(chmods, 0);
  });

  test('the fallback directory is under HOME', () async {
    // Not under the system temporary directory, which is shared on Linux.
    final home = p.join(Directory.current.path, '.dart_tool', 'home-$pid');
    final realHome = homeDirectory;
    final realFallback = cacheFallbackDirectory;
    addTearDown(() {
      homeDirectory = realHome;
      cacheFallbackDirectory = realFallback;
    });
    homeDirectory = () => home;
    cacheFallbackDirectory = defaultFallbackDirectory;

    final fallback = await cacheFallbackDirectory('planka');

    final expectedPath = cachePlatformName() == 'linux'
        ? p.join(home, '.cache', 'planka')
        : p.join(home, '.local', 'share', 'planka');
    expect(fallback.path, expectedPath);
  });

  test('the fallback fails without a home directory', () async {
    final realHome = homeDirectory;
    final realFallback = cacheFallbackDirectory;
    addTearDown(() {
      homeDirectory = realHome;
      cacheFallbackDirectory = realFallback;
    });
    homeDirectory = () => null;
    cacheFallbackDirectory = defaultFallbackDirectory;

    await expectLater(
      resolvePrivateCacheSupportDirectory(appName: 'planka'),
      throwsA(isA<CachePermissionException>()),
    );
  });

  test(
    'the fallback fails when HOME is in a shared temporary directory',
    () async {
    final realHome = homeDirectory;
    final realFallback = cacheFallbackDirectory;
    addTearDown(() {
      homeDirectory = realHome;
      cacheFallbackDirectory = realFallback;
    });
    homeDirectory = () => '/tmp/planka-home-$pid';
    cacheFallbackDirectory = defaultFallbackDirectory;

    await expectLater(
      resolvePrivateCacheSupportDirectory(appName: 'planka'),
      throwsA(isA<CachePermissionException>()),
    );
    },
  );

  test('a denied chmod publishes no new marker', () async {
    if (!posix) return;
    _forceTemporaryMode(0x1A4);
    final marker = File(p.join(root.path, '.owner-only'));
    final realChmod = chmodProcess;
    addTearDown(() => chmodProcess = realChmod);
    chmodProcess = (executable, arguments) async =>
        ProcessResult(0, 1, '', 'chmod: Operation not permitted');

    await expectLater(
      writeCacheFile(marker, ''),
      throwsA(isA<CachePermissionException>()),
    );

    expect(marker.existsSync(), isFalse);
    expect(root.listSync().whereType<File>(), isEmpty);
  });

  test(
    'a temporary file that disappears during chmod is not published',
    () async {
      if (!posix) return;
      _forceTemporaryMode(0x1A4);
      final target = File(p.join(root.path, 'vanishing-marker'));
      final realChmod = chmodProcess;
      addTearDown(() => chmodProcess = realChmod);
      chmodProcess = (executable, arguments) async {
        File(arguments.last).deleteSync();
        return ProcessResult(0, 1, '', 'chmod: No such file or directory');
      };

      await expectLater(
        writeCacheFile(target, 'x'),
        throwsA(isA<CachePermissionException>()),
      );

      expect(target.existsSync(), isFalse);
      expect(root.listSync().whereType<File>(), isEmpty);
    },
  );

  test(
    'a failed chmod names the path, the mode and the redacted stderr',
    () async {
      if (!posix) return;
      final file = File(p.join(root.path, 'named.json'))
        ..writeAsStringSync('{}');
      await Process.run('chmod', ['644', file.path]);
      final realChmod = chmodProcess;
      addTearDown(() => chmodProcess = realChmod);
      chmodProcess = (executable, arguments) async => ProcessResult(
        0,
        1,
        '',
        'chmod: ${file.path}: Operation not permitted token=s3cretvalue',
      );

      await expectLater(
        restrictCacheFile(file.path),
        throwsA(
          isA<CachePermissionException>()
              .having(
            (e) => e.message,
            'message',
            allOf(
              contains(file.path),
              contains('600'),
              contains('Operation not permitted'),
              isNot(contains('s3cretvalue')),
            ),
              )
              .having(
            (e) => e.cause?.errorType,
            'cause type',
            'ProcessException',
              )
              .having(
            (e) => e.cause?.message,
            'cause message',
            isNot(contains('s3cretvalue')),
          ),
        ),
      );
    },
  );

  test(
    'a file removed before its chmod does not fail the restriction',
    () async {
    if (!posix) return;
    final file = File(p.join(root.path, 'vanishing.json'))
      ..writeAsStringSync('{}');
    await Process.run('chmod', ['644', file.path]);
    final realChmod = chmodProcess;
    addTearDown(() => chmodProcess = realChmod);
    chmodProcess = (executable, arguments) async {
      file.deleteSync();
      return realChmod(executable, arguments);
    };

    await expectLater(restrictCacheFile(file.path), completes);
    expect(file.existsSync(), isFalse);
    },
  );

  test('a failed cleanup does not replace the chmod error', () async {
    if (!posix) return;
    _forceTemporaryMode(0x1A4);
    final target = File(p.join(root.path, 'unrestricted.json'));
    final realChmod = chmodProcess;
    final realDelete = temporaryFileDelete;
    addTearDown(() {
      chmodProcess = realChmod;
      temporaryFileDelete = realDelete;
    });
    chmodProcess = (executable, arguments) async =>
        ProcessResult(0, 1, '', 'chmod: Operation not permitted');
    temporaryFileDelete = (file) async {
      throw const FileSystemException('delete denied');
    };

    await expectLater(
      writeCacheFile(target, 'new'),
      throwsA(
        isA<CachePermissionException>().having(
          (error) => error.message,
          'message',
          contains('could not be restricted'),
        ),
      ),
    );

    expect(target.existsSync(), isFalse);
    // The temporary sibling survives, but it must hold no board contents.
    final leftovers = root.listSync().whereType<File>().toList();
    expect(leftovers, isNotEmpty);
    for (final leftover in leftovers) {
      expect(leftover.readAsBytesSync(), isEmpty, reason: leftover.path);
    }
  });

  test('a failed chmod is an error and leaves the write undone', () async {
    if (!posix) return;
    _forceTemporaryMode(0x1A4);
    final file = File(p.join(root.path, 'unrestricted.json'))
      ..writeAsStringSync('old');
    await Process.run('chmod', ['644', file.path]);
    final realChmod = chmodProcess;
    addTearDown(() => chmodProcess = realChmod);
    chmodProcess = (executable, arguments) async =>
        ProcessResult(0, 1, '', 'chmod: Operation not permitted');

    await expectLater(
      writeCacheFile(file, 'new'),
      throwsA(isA<CachePermissionException>()),
    );

    expect(file.readAsStringSync(), 'old');
    expect(_mode(file.path), 0x1A4); // 0644 still, nothing was restricted
  });

  test(
    'a batch chmod that loses one file still restricts the others',
    () async {
    if (!posix) return;
      final gone = File(p.join(root.path, 'gone.json'))
        ..writeAsStringSync('{}');
      final kept = File(p.join(root.path, 'kept.json'))
        ..writeAsStringSync('{}');
    await Process.run('chmod', ['644', gone.path, kept.path]);
    final realChmod = chmodProcess;
    addTearDown(() => chmodProcess = realChmod);
    chmodProcess = (executable, arguments) async {
      if (gone.existsSync()) gone.deleteSync();
      return realChmod(executable, arguments);
    };

    await expectLater(restrictCacheTree(root.path), completes);
    expect(_mode(kept.path), 0x180);
    },
  );

  group('symbolic links in the cache location', () {
    // The test root is under the shared temporary directory on Linux, so the
    // negative cases live under the project instead.
    late Directory privateRoot;

    setUp(() {
      privateRoot = Directory(
        p.join(Directory.current.path, '.dart_tool', 'cache-links-$pid'),
      )..createSync(recursive: true);
    });

    tearDown(() => privateRoot.deleteSync(recursive: true));

    test('a symlinked ancestor into shared storage counts as shared', () async {
      if (!posix) return;
      Link(p.join(privateRoot.path, 'share')).createSync('/tmp');

      expect(
        await isSharedTemporaryLocation(
          p.join(privateRoot.path, 'share', 'planka'),
        ),
        isTrue,
      );
      expect(
        await isSharedTemporaryLocation(
          p.join(privateRoot.path, 'private', 'planka'),
        ),
        isFalse,
      );
    });

    test('a link that cannot be resolved is refused, not trusted', () async {
      if (!posix) return;
      Link(
        p.join(privateRoot.path, 'dangling'),
      ).createSync(p.join(privateRoot.path, 'missing-target'));

      await expectLater(
        isSharedTemporaryLocation(p.join(privateRoot.path, 'dangling', 'x')),
        throwsA(
          isA<CachePermissionException>()
              .having(
                (error) => error.cause?.errorType,
                'cause type',
                anyOf('PathNotFoundException', 'FileSystemException'),
              )
              .having(
                (error) => error.cause?.stackTrace,
                'cause stack',
                isNotNull,
              ),
        ),
      );
    });

    test(
      'a fallback reached through a symlinked ancestor is refused',
      () async {
      if (!posix) return;
      final home = Directory(p.join(privateRoot.path, 'home'))..createSync();
      final privateCacheParent = cachePlatformName() == 'linux'
          ? '.cache'
          : '.local';
      Link(p.join(home.path, privateCacheParent)).createSync('/tmp');
      final realHome = homeDirectory;
      final realFallback = cacheFallbackDirectory;
      addTearDown(() {
        homeDirectory = realHome;
        cacheFallbackDirectory = realFallback;
      });
      homeDirectory = () => home.path;
      cacheFallbackDirectory = defaultFallbackDirectory;

      await expectLater(
        resolvePrivateCacheSupportDirectory(appName: 'planka'),
        throwsA(isA<CachePermissionException>()),
      );
      },
    );

    test(
      'a support directory reached through a symlink into /tmp redirects',
      () async {
      if (!posix) return;
      Link(p.join(privateRoot.path, 'share')).createSync('/tmp');
      TestWidgetsFlutterBinding.ensureInitialized();
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        return switch (call.method) {
          'getApplicationSupportDirectory' => p.join(
            privateRoot.path,
            'share',
            'planka-link-$pid',
          ),
          _ => null,
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final realFallback = cacheFallbackDirectory;
      addTearDown(() => cacheFallbackDirectory = realFallback);
      final fallback = Directory(p.join(privateRoot.path, 'fallback'));
      cacheFallbackDirectory = (appName) async => fallback;

      final support = await cacheSupportDirectory();

      expect(support.path, fallback.path);
      },
    );

    test(
      'a private linked support directory resolves before restriction',
      () async {
      if (!posix) return;
      final target = Directory(p.join(privateRoot.path, 'support-target'))
        ..createSync();
      final supportLink = Link(p.join(privateRoot.path, 'support-link'))
        ..createSync(target.path);
      TestWidgetsFlutterBinding.ensureInitialized();
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        return switch (call.method) {
          'getApplicationSupportDirectory' => supportLink.path,
          _ => null,
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final support = await cacheSupportDirectory();
      await restrictCacheDirectory(support.path);

      expect(support.path, target.path);
      expect(_mode(target.path), 0x1C0);
      },
    );
  });

  group('upgrading a cache left in shared storage', () {
    late Directory privateRoot;
    late Directory shared;

    setUp(() {
      privateRoot = Directory(
        p.join(Directory.current.path, '.dart_tool', 'cache-upgrade-$pid'),
      )..createSync(recursive: true);
      shared = Directory('/tmp/planka-upgrade-$pid')..createSync();
    });

    tearDown(() {
      if (shared.existsSync()) shared.deleteSync(recursive: true);
      privateRoot.deleteSync(recursive: true);
    });

    test('current board and image caches move to private storage', () async {
      if (!posix) return;
      // Default-mode files written by an earlier build.
      final bucket = Directory(
        p.join(shared.path, 'envelope_cache', 'account-a'),
      )..createSync(recursive: true);
      final board = File(p.join(bucket.path, 'board.json'))
        ..writeAsStringSync('{"board":"kept"}');
      await Process.run('chmod', ['644', board.path]);
      final failed = Directory(
        p.join(shared.path, 'envelope_cache_fail_closed', 'account-a'),
      )..createSync(recursive: true);
      File(p.join(failed.path, 'x.failed')).writeAsStringSync('');
      final imageHash = List.filled(64, 'a').join();
      final index = File(p.join(shared.path, 'planka-images-$imageHash.json'))
        ..writeAsStringSync('[]');
      final databaseSidecar = File(
        p.join(shared.path, 'planka-images-$imageHash.db-wal'),
      )..writeAsStringSync('sidecar');
      final images = Directory(p.join(shared.path, 'planka-images-$imageHash'))
        ..createSync();
      File(p.join(images.path, 'image.bin')).writeAsStringSync('img');
      final archive = Directory(p.join(shared.path, 'planka-images-archive'))
        ..createSync();
      final invalidImageIndex = File(
        p.join(shared.path, 'planka-images-not-a-hash.json'),
      )..writeAsStringSync('keep');
      // A link planted in the shared bucket must never be followed.
      final outside = File(p.join(privateRoot.path, 'outside.txt'))
        ..writeAsStringSync('not ours');
      Link(p.join(bucket.path, 'planted')).createSync(outside.path);
      final unrelatedLink = Link(p.join(shared.path, 'unrelated-link'))
        ..createSync(outside.path);

      TestWidgetsFlutterBinding.ensureInitialized();
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        return switch (call.method) {
          'getApplicationSupportDirectory' => shared.path,
          _ => null,
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final realFallback = cacheFallbackDirectory;
      addTearDown(() => cacheFallbackDirectory = realFallback);
      final fallback = Directory(p.join(privateRoot.path, 'private'));
      cacheFallbackDirectory = (appName) async => fallback;

      // The path is returned only after one-time migration has prepared it.
      final support = await cacheSupportDirectory();
      expect(support.path, fallback.path);

      final moved = File(
        p.join(support.path, 'envelope_cache', 'account-a', 'board.json'),
      );
      expect(moved.readAsStringSync(), '{"board":"kept"}');
      expect(_mode(moved.path), 0x180);
      expect(_mode(moved.parent.path), 0x1C0);
      expect(
        File(
          p.join(
            support.path,
            'envelope_cache_fail_closed',
            'account-a',
            'x.failed',
          ),
        ).existsSync(),
        isTrue,
      );
      expect(bucket.existsSync(), isFalse);
      final movedIndex = File(p.join(fallback.path, p.basename(index.path)));
      final movedSidecar = File(
        p.join(fallback.path, p.basename(databaseSidecar.path)),
      );
      final movedImages = Directory(
        p.join(fallback.path, p.basename(images.path)),
      );
      final movedImage = File(p.join(movedImages.path, 'image.bin'));
      expect(movedIndex.readAsStringSync(), '[]');
      expect(movedSidecar.readAsStringSync(), 'sidecar');
      expect(movedImage.readAsStringSync(), 'img');
      expect(_mode(movedIndex.path), 0x180);
      expect(_mode(movedSidecar.path), 0x180);
      expect(_mode(movedImages.path), 0x1C0);
      expect(_mode(movedImage.path), 0x180);
      expect(index.existsSync(), isFalse);
      expect(databaseSidecar.existsSync(), isFalse);
      expect(images.existsSync(), isFalse);
      expect(archive.existsSync(), isTrue);
      expect(invalidImageIndex.readAsStringSync(), 'keep');
      expect(
        FileSystemEntity.typeSync(unrelatedLink.path, followLinks: false),
        FileSystemEntityType.link,
      );
      expect(
        FileSystemEntity.typeSync(
          p.join(bucket.path, 'planted'),
          followLinks: false,
        ),
        FileSystemEntityType.notFound,
      );
      expect(outside.readAsStringSync(), 'not ours');
    });

    test(
      'shared cache migration batches ownership checks for board files',
      () async {
        if (!posix) return;
        const fileCount = 130;
        final bucket = Directory(
          p.join(shared.path, 'envelope_cache', 'account-a'),
        )..createSync(recursive: true);
        for (var index = 0; index < fileCount; index++) {
          File(
            p.join(bucket.path, 'board-$index.json'),
          ).writeAsStringSync('{}');
        }

        TestWidgetsFlutterBinding.ensureInitialized();
        const channel = MethodChannel('plugins.flutter.io/path_provider');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(channel, (call) async {
          return switch (call.method) {
            'getApplicationSupportDirectory' => shared.path,
            _ => null,
          };
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        final realFallback = cacheFallbackDirectory;
        addTearDown(() => cacheFallbackDirectory = realFallback);
        final fallback = Directory(p.join(privateRoot.path, 'private-batched'));
        cacheFallbackDirectory = (appName) async => fallback;

        final realOwnershipProcess = cacheOwnershipProcess;
        addTearDown(() => cacheOwnershipProcess = realOwnershipProcess);
        const uid = '12345';
        final statBatchSizes = <int>[];
        cacheOwnershipProcess = (executable, arguments) async {
          if (executable == 'id') return ProcessResult(0, 0, uid, '');
          final firstPathArgument = cachePlatformName() == 'macos' ? 2 : 3;
          final pathCount = arguments.length - firstPathArgument;
          statBatchSizes.add(pathCount);
          return ProcessResult(
            0,
            0,
            List.filled(pathCount, uid).join('\n'),
            '',
          );
        };

        await prepareCacheSupportDirectory();

        // Deletion also checks the source parent once before descending.
        expect(statBatchSizes, [1, 1, 64, 64, 2, 1, 1, 1, 1, 64, 64, 2]);
        expect(
          Directory(
            p.join(fallback.path, 'envelope_cache', 'account-a'),
          ).listSync().whereType<File>(),
          hasLength(fileCount),
        );
        expect(bucket.existsSync(), isFalse);
      },
    );

    test(
      'a failed board migration is retried by the next prepare',
      () async {
        if (!posix || !Platform.isLinux) return;
        final bucket = Directory(
          p.join(shared.path, 'envelope_cache', 'account-a'),
        )..createSync(recursive: true);
        final board = File(p.join(bucket.path, 'board.json'))
          ..writeAsStringSync('{"board":"offline"}');

        TestWidgetsFlutterBinding.ensureInitialized();
        const channel = MethodChannel('plugins.flutter.io/path_provider');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(channel, (call) async {
          return call.method == 'getApplicationSupportDirectory'
              ? shared.path
              : null;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

        final realFallback = cacheFallbackDirectory;
        addTearDown(() => cacheFallbackDirectory = realFallback);
        final fallback = Directory(p.join(privateRoot.path, 'private-retry'));
        cacheFallbackDirectory = (appName) async => fallback;

        final realOwnershipProcess = cacheOwnershipProcess;
        addTearDown(() => cacheOwnershipProcess = realOwnershipProcess);
        final uid = (await Process.run('id', ['-u'])).stdout.toString().trim();
        var failedBoardOwnershipChecks = 0;
        cacheOwnershipProcess = (executable, arguments) async {
          if (executable == 'id') return ProcessResult(0, 0, uid, '');
          final firstPathArgument = cachePlatformName() == 'macos' ? 2 : 3;
          final paths = arguments.skip(firstPathArgument).toList();
          if (paths.contains(p.join(shared.path, 'envelope_cache')) &&
              failedBoardOwnershipChecks == 0) {
            failedBoardOwnershipChecks++;
            return ProcessResult(0, 1, '', 'stat denied once');
          }
          return ProcessResult(
            0,
            0,
            List.filled(paths.length, uid).join('\n'),
            '',
          );
        };

        final location = await resolveCacheSupportLocation();
        await expectLater(
          location.prepare(),
          throwsA(isA<CacheSupportMigrationException>()),
        );
        expect(board.existsSync(), isTrue);

        final prepared = await location.prepare();

        expect(prepared.path, fallback.path);
        expect(failedBoardOwnershipChecks, 1);
        expect(
          File(
            p.join(prepared.path, 'envelope_cache', 'account-a', 'board.json'),
          ).readAsStringSync(),
          '{"board":"offline"}',
        );
        expect(board.existsSync(), isFalse);
      },
    );

    test(
      'shared board migration leaves a foreign-owned root untouched',
      () async {
        if (!posix) return;
        TestWidgetsFlutterBinding.ensureInitialized();
        final supportSource = Directory(
          p.join(shared.path, 'foreign-board-source'),
        )..createSync();
        final boardRoot = Directory(
          p.join(supportSource.path, 'envelope_cache'),
        )..createSync();
        final board = File(p.join(boardRoot.path, 'account-a', 'board.json'))
          ..createSync(recursive: true);
        board.writeAsStringSync('offline');
        final resolvedBoardRoot = await resolveCacheLocationPath(
          boardRoot.path,
        );

        final realFallback = cacheFallbackDirectory;
        addTearDown(() => cacheFallbackDirectory = realFallback);
        final fallback = Directory(
          p.join(privateRoot.path, 'private-foreign-board'),
        );
        cacheFallbackDirectory = (appName) async => fallback;
        const channel = MethodChannel('plugins.flutter.io/path_provider');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(channel, (call) async {
          return call.method == 'getApplicationSupportDirectory'
              ? supportSource.path
              : null;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

        final realOwnership = cacheOwnershipProcess;
        addTearDown(() => cacheOwnershipProcess = realOwnership);
        final uid = (await Process.run('id', ['-u'])).stdout.toString().trim();
        final foreignUid = int.parse(uid) == 0 ? '1' : '0';
        final checkedPaths = <String>[];
        cacheOwnershipProcess = (executable, arguments) async {
          if (executable == 'id') {
            return ProcessResult(0, 0, '$uid\n', '');
          }
          if (executable == 'stat') {
            final firstPathArgument = cachePlatformName() == 'macos' ? 2 : 3;
            final paths = arguments.skip(firstPathArgument).toList();
            checkedPaths.addAll(paths);
            return ProcessResult(
              0,
              0,
              paths
                  .map(
                    (path) =>
                        p.equals(path, resolvedBoardRoot) ? foreignUid : uid,
                  )
                  .join('\n'),
              '',
            );
          }
          return realOwnership(executable, arguments);
        };

        final messages = <String>[];
        final realDebugPrint = debugPrint;
        debugPrint = (String? message, {int? wrapWidth}) {
          if (message != null) messages.add(message);
        };
        addTearDown(() => debugPrint = realDebugPrint);

        await expectLater(
          prepareCacheSupportDirectory(),
          throwsA(isA<CachePermissionException>()),
        );

        expect(checkedPaths, [resolvedBoardRoot]);
        expect(board.readAsStringSync(), 'offline');
        expect(
          File(
            p.join(fallback.path, 'envelope_cache', 'account-a', 'board.json'),
          ).existsSync(),
          isFalse,
        );
        expect(
          messages.any(
            (message) =>
                message.contains('directory is not owned by the current user'),
          ),
          isTrue,
        );
      },
    );

    test(
      'fallback retries board migration after support becomes private',
      () async {
        if (!Platform.isLinux) return;
        TestWidgetsFlutterBinding.ensureInitialized();
        final dataHome = Directory(linuxXdgDataHomePath()!)
          ..createSync(recursive: true);
        await Process.run('chmod', ['755', dataHome.path]);
        final support = Directory(
          p.join(dataHome.path, 'app.planka.planka_app'),
        )..createSync();
        const account = 'https://planka.example#retry-after-restart';
        const key = '$account-projects';
        final seed = EnvelopeCache(directory: support);
        await seed.put(
          key,
          Envelope.parse({
            'item': {'id': 'board-1', 'name': 'offline recovered'},
          }),
        );
        final boardRoot = Directory(p.join(support.path, 'envelope_cache'));
        final bucketName = 'account-${sha256.convert(utf8.encode(account))}';
        final bucket = Directory(p.join(boardRoot.path, bucketName));
        final board = File(
          p.join(bucket.path, '${sha256.convert(utf8.encode(key))}.json'),
        );
        await Process.run('chmod', ['755', support.path]);
        await Process.run('chmod', ['755', boardRoot.path]);
        await Process.run('chmod', ['755', bucket.path]);
        await Process.run('chmod', ['644', board.path]);

        const channel = MethodChannel('plugins.flutter.io/path_provider');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(channel, (call) async {
          return call.method == 'getApplicationSupportDirectory'
              ? support.path
              : null;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        final fallback = Directory(
          p.join(privateRoot.path, 'retry-after-restart-fallback'),
        );
        final realFallback = cacheFallbackDirectory;
        cacheFallbackDirectory = (appName) async => fallback;
        addTearDown(() => cacheFallbackDirectory = realFallback);

        final realOwnership = cacheOwnershipProcess;
        final realGroupProcess = cachePrimaryGroupProcess;
        cachePrimaryGroupProcess = (executable, arguments) async =>
            ProcessResult(
              0,
              0,
              executable == 'id' ? 'primary-group\n' : 'other-group\n',
              '',
            );
        addTearDown(() => cachePrimaryGroupProcess = realGroupProcess);
        final uid = (await Process.run('id', ['-u'])).stdout.toString().trim();
        final foreignUid = int.parse(uid) == 0 ? '1' : '0';
        var rejectBoardOwnership = true;
        cacheOwnershipProcess = (executable, arguments) async {
          if (executable == 'id') {
            return ProcessResult(0, 0, '$uid\n', '');
          }
          if (executable == 'stat' && rejectBoardOwnership) {
            final paths = arguments.skip(3).toList();
            return ProcessResult(
              0,
              0,
              paths
                  .map(
                    (path) => p.equals(path, boardRoot.path) ? foreignUid : uid,
                  )
                  .join('\n'),
              '',
            );
          }
          return realOwnership(executable, arguments);
        };
        addTearDown(() => cacheOwnershipProcess = realOwnership);

        await Process.run('chmod', ['775', dataHome.path]);
        await expectLater(
          prepareCacheSupportDirectory(),
          throwsA(isA<CachePermissionException>()),
        );
        expect(fallback.existsSync(), isTrue);
        expect(
          File(
            p.join(
              fallback.path,
              'envelope_cache',
              bucketName,
              board.uri.pathSegments.last,
            ),
          ).existsSync(),
          isFalse,
        );

        await Process.run('chmod', ['755', dataHome.path]);
        rejectBoardOwnership = false;
        resetCachePermissionProcessStateForTesting();

        final recovered = await EnvelopeCache().get(key);

        expect(recovered?.item['name'], 'offline recovered');
        expect(boardRoot.existsSync(), isFalse);
        expect(
          File(
            p.join(
              fallback.path,
              'envelope_cache',
              bucketName,
              board.uri.pathSegments.last,
          ),
          ).existsSync(),
          isTrue,
        );
      },
    );

    test(
      'a mismatched destination marker keeps the board unreadable',
      () async {
        if (!posix) return;
        TestWidgetsFlutterBinding.ensureInitialized();
        const account = 'https://planka.example#destination-marker-mismatch';
        final key = '$account-projects';
        final source = Directory(
          p.join(shared.path, 'destination-marker-mismatch'),
        )..createSync();
        final accountBucket = 'account-${sha256.convert(utf8.encode(account))}';
        final keyHash = sha256.convert(utf8.encode(key));
        final board = File(
          p.join(source.path, 'envelope_cache', accountBucket, '$keyHash.json'),
        )..createSync(recursive: true);
        board.writeAsStringSync(
          '{"item":{"id":"board-1","name":"stale board"}}',
        );
        final markerRoot = Directory(
          p.join(source.path, 'envelope_cache_delete_intents'),
        );
        final sharedMarker = File(
          p.join(markerRoot.path, accountBucket, '$keyHash.pending'),
        )..createSync(recursive: true);
        sharedMarker.writeAsStringSync('pending');

        final fallback = Directory(
          p.join(privateRoot.path, 'private-marker-mismatch'),
        );
        final destinationMarker = File(
          p.join(
            fallback.path,
            'envelope_cache_delete_intents',
            accountBucket,
            '$keyHash.pending',
          ),
        )..createSync(recursive: true);
        destinationMarker.writeAsStringSync('different destination data');
        final realFallback = cacheFallbackDirectory;
        addTearDown(() => cacheFallbackDirectory = realFallback);
        cacheFallbackDirectory = (appName) async => fallback;

        const channel = MethodChannel('plugins.flutter.io/path_provider');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(channel, (call) async {
          return call.method == 'getApplicationSupportDirectory'
              ? source.path
              : null;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        final previousDebugPrint = debugPrint;
        final messages = <String>[];
        debugPrint = (String? message, {int? wrapWidth}) {
          if (message != null) messages.add(message);
        };
        addTearDown(() => debugPrint = previousDebugPrint);

        final reader = EnvelopeCache();
        expect(await reader.get(key), isNull);

        expect(sharedMarker.existsSync(), isTrue);
        expect(board.existsSync(), isTrue);
        expect(
          File(
            p.join(
              fallback.path,
              'envelope_cache',
              accountBucket,
              '$keyHash.json',
            ),
          ).existsSync(),
          isFalse,
        );
        expect(
          messages.any(
            (message) =>
                message.contains(source.path) &&
                message.contains(sharedMarker.path) &&
                message.contains('destination contents differ'),
          ),
          isTrue,
        );
      },
    );

    test(
      'a leaf symlink into shared storage migrates legacy board data',
      () async {
        if (!posix) return;
        final linkedSupport = Directory(p.join(shared.path, 'linked-support'))
          ..createSync();
        final bucket = Directory(
          p.join(linkedSupport.path, 'envelope_cache', 'account-a'),
        )..createSync(recursive: true);
        File(
          p.join(bucket.path, 'board.json'),
        ).writeAsStringSync('{"board":"kept"}');
        final supportLink = Link(p.join(privateRoot.path, 'support-link'))
          ..createSync(linkedSupport.path);

        TestWidgetsFlutterBinding.ensureInitialized();
        const channel = MethodChannel('plugins.flutter.io/path_provider');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(channel, (call) async {
          return switch (call.method) {
            'getApplicationSupportDirectory' => supportLink.path,
            _ => null,
          };
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        final realFallback = cacheFallbackDirectory;
        addTearDown(() => cacheFallbackDirectory = realFallback);
        final fallback = Directory(p.join(privateRoot.path, 'private'));
        cacheFallbackDirectory = (appName) async => fallback;

        final support = await prepareCacheSupportDirectory();

        final moved = File(
          p.join(support.path, 'envelope_cache', 'account-a', 'board.json'),
        );
        expect(support.path, fallback.path);
        expect(moved.readAsStringSync(), '{"board":"kept"}');
        expect(bucket.existsSync(), isFalse);
      },
    );

    test(
      'an executable-named legacy directory keeps one fallback after relaunch',
      () async {
        if (!Platform.isLinux) return;
        final realPlatform = cachePlatformName;
        final realDataHome = linuxXdgDataHomePath;
        final realFallback = cacheFallbackDirectory;
        addTearDown(() {
          cachePlatformName = realPlatform;
          linuxXdgDataHomePath = realDataHome;
          cacheFallbackDirectory = realFallback;
        });
        cachePlatformName = () => 'linux';
        linuxXdgDataHomePath = () => shared.path;
        final executableName = p.basenameWithoutExtension(
          Platform.resolvedExecutable,
        );
        final legacy = Directory(p.join(shared.path, executableName))
          ..createSync();
        final oldBoard = Directory(
          p.join(legacy.path, 'envelope_cache', 'account-a'),
        )..createSync(recursive: true);
        File(p.join(oldBoard.path, 'board.json')).writeAsStringSync('offline');
        final fallbackNames = <String>[];
        cacheFallbackDirectory = (appName) async {
          fallbackNames.add(appName);
          return Directory(p.join(privateRoot.path, 'fallback', appName));
        };

        final first = await prepareCacheSupportDirectory();
        final expected = p.join(
          privateRoot.path,
          'fallback',
          'app.planka.planka_app',
        );
        expect(first.path, expected);
        expect(
          File(
            p.join(first.path, 'envelope_cache', 'account-a', 'board.json'),
          ).readAsStringSync(),
          'offline',
        );

        legacy.deleteSync(recursive: true);
        final second = await prepareCacheSupportDirectory();

        expect(second.path, expected);
        expect(fallbackNames, [
          'app.planka.planka_app',
          'app.planka.planka_app',
        ]);
      },
    );

    test(
      'support migration leaves a foreign-owned image namespace untouched',
      () async {
        if (!posix) return;
        TestWidgetsFlutterBinding.ensureInitialized();
        final supportSource = Directory(
          p.join(shared.path, 'foreign-image-source'),
        )..createSync();
        final imageHash = List.filled(64, 'c').join();
        final images = Directory(
          p.join(supportSource.path, 'planka-images-$imageHash'),
        )..createSync();
        final image = File(p.join(images.path, 'image.bin'))
          ..writeAsStringSync('keep');
        final resolvedImagesPath = await resolveCacheLocationPath(images.path);

        final realFallback = cacheFallbackDirectory;
        addTearDown(() => cacheFallbackDirectory = realFallback);
        final fallback = Directory(
          p.join(privateRoot.path, 'private-foreign-image'),
        );
        cacheFallbackDirectory = (appName) async => fallback;
        const channel = MethodChannel('plugins.flutter.io/path_provider');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(channel, (call) async {
          return call.method == 'getApplicationSupportDirectory'
              ? supportSource.path
              : null;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

        final realOwnership = cacheOwnershipProcess;
        addTearDown(() => cacheOwnershipProcess = realOwnership);
        final uid = (await Process.run('id', ['-u'])).stdout.toString().trim();
        final foreignUid = int.parse(uid) == 0 ? '1' : '0';
        final checkedPaths = <String>[];
        cacheOwnershipProcess = (executable, arguments) async {
          if (executable == 'id') {
            return ProcessResult(0, 0, '$uid\n', '');
          }
          if (executable == 'stat') {
            final firstPathArgument = cachePlatformName() == 'macos' ? 2 : 3;
            final paths = arguments.skip(firstPathArgument).toList();
            checkedPaths.addAll(paths);
            return ProcessResult(
              0,
              0,
              paths
                  .map(
                    (path) =>
                        p.equals(path, resolvedImagesPath) ? foreignUid : uid,
                  )
                  .join('\n'),
              '',
            );
          }
          return realOwnership(executable, arguments);
        };

        final messages = <String>[];
        final realDebugPrint = debugPrint;
        debugPrint = (String? message, {int? wrapWidth}) {
          if (message != null) messages.add(message);
        };
        addTearDown(() => debugPrint = realDebugPrint);

        final resolved = await prepareCacheSupportDirectory();

        expect(resolved.path, fallback.path);
        expect(images.existsSync(), isTrue);
        expect(image.readAsStringSync(), 'keep');
        // The follow-up permission pass must also stop at the foreign root.
        expect(checkedPaths.toSet(), {resolvedImagesPath});
        expect(
          messages.any(
            (message) =>
                message.contains('directory is not owned by the current user'),
          ),
          isTrue,
        );
      },
    );

    test(
      'an image index that cannot be removed does not block offline board reads or account removal',
      () async {
        if (!posix) return;
        TestWidgetsFlutterBinding.ensureInitialized();
        const account = 'https://planka.example#image-index-migration';
        const key = '$account-projects';
        final supportSource = Directory(
          p.join(shared.path, 'image-index-failure-source'),
        )..createSync();
        final seed = EnvelopeCache(directory: supportSource);
        await seed.put(
          key,
          Envelope.parse({
            'item': {'id': 'board-1', 'name': 'offline board'},
          }),
        );
        expect((await seed.get(key))?.item['name'], 'offline board');
        final imageHash = List.filled(64, 'b').join();
        final imageIndex = File(
          p.join(supportSource.path, 'planka-images-$imageHash.json'),
        )..writeAsStringSync('[]');
        await Process.run('chmod', ['644', imageIndex.path]);
        final realDelete = legacySharedCacheEntryDelete;
        addTearDown(() => legacySharedCacheEntryDelete = realDelete);
        legacySharedCacheEntryDelete = (path) async {
          if (p.equals(
            await File(path).resolveSymbolicLinks(),
            await imageIndex.resolveSymbolicLinks(),
          )) {
            throw FileSystemException('delete denied', path);
          }
          await realDelete(path);
        };
        final realFallback = cacheFallbackDirectory;
        addTearDown(() => cacheFallbackDirectory = realFallback);
        final fallback = Directory(
          p.join(privateRoot.path, 'private-image-index'),
        );
        cacheFallbackDirectory = (appName) async => fallback;
        const channel = MethodChannel('plugins.flutter.io/path_provider');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(channel, (call) async {
          return switch (call.method) {
            'getApplicationSupportDirectory' => supportSource.path,
            _ => null,
          };
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        final messages = <String>[];
        final realDebugPrint = debugPrint;
        addTearDown(() => debugPrint = realDebugPrint);
        debugPrint = (String? message, {int? wrapWidth}) {
          if (message != null) messages.add(message);
        };
        final cache = EnvelopeCache();

        final offline = await cache.get(key);

        expect(offline?.item['name'], 'offline board');
        expect(imageIndex.existsSync(), isTrue);
        expect(_mode(imageIndex.path), 0x180);
        final migratedImageIndex = File(
          p.join(fallback.path, p.basename(imageIndex.path)),
        );
        expect(migratedImageIndex.readAsStringSync(), '[]');
        expect(_mode(migratedImageIndex.path), 0x180);
        expect(
          messages,
          contains(startsWith('legacy image cache entry not removed')),
        );

        await cache.purgeAccount(account);

        expect(
          Directory(
            p.join(
              fallback.path,
              'envelope_cache',
              'account-${sha256.convert(utf8.encode(account))}',
            ),
          ).existsSync(),
          isFalse,
        );
        expect(imageIndex.existsSync(), isTrue);
        expect(migratedImageIndex.existsSync(), isTrue);
      },
    );

    test(
      'an unsafe image left in shared storage blocks fallback until retry',
      () async {
        if (!posix) return;
        TestWidgetsFlutterBinding.ensureInitialized();
        final source = Directory(p.join(shared.path, 'unsafe-image'))
          ..createSync();
        final fallback = Directory(p.join(privateRoot.path, 'image-retry'))
          ..createSync();
        final name = 'planka-images-${List.filled(64, 'd').join()}';
        final images = Directory(p.join(source.path, name))..createSync();
        final image = File(p.join(images.path, 'cover'))
          ..writeAsStringSync('old');
        await Process.run('chmod', ['644', image.path]);
        final destination = Directory(p.join(fallback.path, name))
          ..createSync();
        File(p.join(destination.path, 'cover')).writeAsStringSync('new');
        final realFallback = cacheFallbackDirectory;
        final realChmod = chmodProcess;
        const channel = MethodChannel('plugins.flutter.io/path_provider');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(channel, (_) async => source.path);
        addTearDown(() {
          messenger.setMockMethodCallHandler(channel, null);
          cacheFallbackDirectory = realFallback;
          chmodProcess = realChmod;
        });
        cacheFallbackDirectory = (_) async => fallback;
        final path = await image.resolveSymbolicLinks();
        chmodProcess = (executable, arguments) async {
          if (arguments.contains(path)) {
            return ProcessResult(0, 1, '', 'denied');
          }
          return realChmod(executable, arguments);
        };
        final location = await resolveCacheSupportLocation();
        await expectLater(
          location.prepare(),
          throwsA(isA<CacheSupportMigrationException>()),
        );
        chmodProcess = realChmod;
        expect((await location.prepare()).path, fallback.path);
        expect(_mode(images.path), 0x1C0);
        expect(_mode(image.path), 0x180);
        expect(image.readAsStringSync(), 'old');
      },
    );

    for (final failedCommand in ['id', 'stat']) {
      test(
        'a failed $failedCommand ownership check is retried on next prepare',
        () async {
          if (!posix) return;
          final source = Directory(
            p.join(shared.path, 'support-$failedCommand'),
          )..createSync();
          final bucket = Directory(
            p.join(source.path, 'envelope_cache', 'account-a'),
          )..createSync(recursive: true);
          File(p.join(bucket.path, 'board.json')).writeAsStringSync('board');
          TestWidgetsFlutterBinding.ensureInitialized();
          const channel = MethodChannel('plugins.flutter.io/path_provider');
          final messenger =
              TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
          messenger.setMockMethodCallHandler(channel, (call) async {
            return switch (call.method) {
              'getApplicationSupportDirectory' => source.path,
              _ => null,
            };
          });
          addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
          final realFallback = cacheFallbackDirectory;
          addTearDown(() => cacheFallbackDirectory = realFallback);
          final fallback = Directory(
            p.join(privateRoot.path, 'private-$failedCommand'),
          );
          cacheFallbackDirectory = (appName) async => fallback;
          final realOwnershipProcess = cacheOwnershipProcess;
          addTearDown(() => cacheOwnershipProcess = realOwnershipProcess);
          final uid = (await Process.run('id', ['-u'])).stdout as String;
          var ownershipCalls = 0;
          cacheOwnershipProcess = (executable, arguments) async {
            ownershipCalls++;
            if (executable == 'id' && failedCommand == 'id') {
              return ProcessResult(0, 1, '', 'id denied');
            }
            if (executable == 'id') return ProcessResult(0, 0, uid, '');
            return ProcessResult(0, 1, '', 'stat denied');
          };
          final messages = <String>[];
          final realDebugPrint = debugPrint;
          addTearDown(() => debugPrint = realDebugPrint);
          debugPrint = (String? message, {int? wrapWidth}) {
            if (message != null) messages.add(message);
          };

          await expectLater(
            prepareCacheSupportDirectory(),
            throwsA(isA<CachePermissionException>()),
          );

          expect(bucket.existsSync(), isTrue);
          expect(
            File(
              p.join(
                fallback.path,
                'envelope_cache',
                'account-a',
                'board.json',
              ),
            ).existsSync(),
            isFalse,
          );
          expect(
            messages,
            contains(startsWith('legacy cache ownership check failed')),
          );

          final callsAfterFailure = ownershipCalls;
          await expectLater(
            prepareCacheSupportDirectory(),
            throwsA(isA<CachePermissionException>()),
          );

          expect(ownershipCalls, greaterThan(callsAfterFailure));
          expect(bucket.existsSync(), isTrue);
          expect(
            File(
              p.join(
                fallback.path,
                'envelope_cache',
                'account-a',
                'board.json',
              ),
            ).existsSync(),
            isFalse,
          );

          cacheOwnershipProcess = realOwnershipProcess;
          resetCachePermissionProcessStateForTesting();
          await expectLater(prepareCacheSupportDirectory(), completes);

          expect(bucket.existsSync(), isFalse);
          expect(
            File(
              p.join(
                fallback.path,
                'envelope_cache',
                'account-a',
                'board.json',
              ),
            ).readAsStringSync(),
            'board',
          );
        },
      );
    }
  });
}
