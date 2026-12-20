import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:planka_app/api/envelope.dart';
import 'package:planka_app/cache_lifecycle.dart';
import 'package:planka_app/cache_permissions.dart';
import 'package:planka_app/cache_purge.dart';
import 'package:planka_app/security_redaction.dart';
import 'package:planka_app/state/envelope_cache.dart';

void _forceModeAtPermissionCheck(
  bool Function(String path) matches,
  String mode,
) {
  final realObserver = permissionCheckObserver;
  addTearDown(() => permissionCheckObserver = realObserver);
  permissionCheckObserver = (path) {
    realObserver(path);
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    if (matches(path) && type != FileSystemEntityType.notFound) {
      Process.runSync('chmod', [mode, path]);
    }
  };
}

void main() {
  final pathFixtures = Directory(
    p.join(Directory.current.path, '.dart_tool', 'envelope-cache-paths-$pid'),
  );
  final originalHomeDirectory = homeDirectory;
  final originalXdgDataHomePath = linuxXdgDataHomePath;
  final originalFallbackDirectory = cacheFallbackDirectory;

  setUpAll(() {
    pathFixtures.createSync(recursive: true);
    homeDirectory = () => pathFixtures.path;
    linuxXdgDataHomePath = () => p.join(pathFixtures.path, 'xdg-data-home');
    cacheFallbackDirectory = (appName) async =>
        Directory(p.join(pathFixtures.path, 'fallback', appName));
  });

  tearDownAll(() {
    homeDirectory = originalHomeDirectory;
    linuxXdgDataHomePath = originalXdgDataHomePath;
    cacheFallbackDirectory = originalFallbackDirectory;
    if (pathFixtures.existsSync()) pathFixtures.deleteSync(recursive: true);
  });

  late Directory dir;
  late EnvelopeCache cache;
  late AccountCacheLifecycle lifecycle;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('envelope_cache_test');
    lifecycle = AccountCacheLifecycle();
    cache = EnvelopeCache(directory: dir, lifecycle: lifecycle);
  });

  tearDown(() => dir.deleteSync(recursive: true));

  Envelope env(String name) => Envelope.parse({
    'item': {'id': '1', 'name': name},
  });

  Future<void> chmod(String mode, String path) async {
    if (Platform.isWindows) return;
    final result = await Process.run('chmod', [mode, path]);
    if (result.exitCode != 0) throw StateError('chmod failed');
  }

  Future<Directory> sharedOutsideDirectory(String prefix) async {
    final outside = await Directory.systemTemp.createTemp(prefix);
    await chmod('755', outside.path);
    addTearDown(() => outside.delete(recursive: true));
    return outside;
  }

  test('put/get round-trips an envelope', () async {
    await cache.put('k', env('hello'));
    final got = await cache.get('k');
    expect(got!.item['name'], 'hello');
  });

  test(
    'a symlinked cache base is rejected without writing to its target',
    () async {
      if (Platform.isWindows) return;
      final outside = await sharedOutsideDirectory('envelope-outside-base');
      final linkedBase = Link('${dir.path}/linked-base')
        ..createSync(outside.path);
      final linkedCache = EnvelopeCache(
        directory: Directory(linkedBase.path),
        lifecycle: lifecycle,
      );

      await linkedCache.put('k', env('must stay out'));

      expect(outside.listSync(recursive: true, followLinks: false), isEmpty);
    },
  );

  test(
    'a symlinked cache root is rejected without writing to its target',
    () async {
      if (Platform.isWindows) return;
      final outside = await sharedOutsideDirectory('envelope-outside-root');
      Link('${dir.path}/envelope_cache').createSync(outside.path);

      await cache.put('k', env('must stay out'));

      expect(outside.listSync(recursive: true, followLinks: false), isEmpty);
    },
  );

  test(
    'a symlinked account bucket is rejected without writing to its target',
    () async {
      if (Platform.isWindows) return;
      final root = Directory('${dir.path}/envelope_cache')..createSync();
      final outside = await sharedOutsideDirectory(
        'envelope-outside-bucket',
      );
      Link('${root.path}/unscoped').createSync(outside.path);

      await cache.put('k', env('must stay out'));

      expect(outside.listSync(recursive: true, followLinks: false), isEmpty);
    },
  );

  test(
    'a removed prepared bucket is recreated for a later offline write',
    () async {
      if (!(Platform.isLinux || Platform.isMacOS)) return;
      const account = 'https://planka.example#removed-prepared-bucket';
      final key = '$account-projects';
      await cache.put(key, env('first'));
      final bucket = Directory(
        p.join(
          dir.path,
          'envelope_cache',
          'account-${sha256.convert(utf8.encode(account))}',
        ),
      );
      await bucket.delete(recursive: true);

      expect(await cache.putReplacement(key, env('second')), isTrue);
      expect((await cache.get(key))!.item['name'], 'second');
    },
  );

  test('iOS cache and marker directories are excluded from backups', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('app.planka/envelope_cache_backup');
    final excludedPaths = <String>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'excludeFromBackup');
      excludedPaths.add(call.arguments as String);
      return null;
    });
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() {
      debugDefaultTargetPlatformOverride = null;
      messenger.setMockMethodCallHandler(channel, null);
    });

    await cache.put('k', env('private board data'));
    await cache.get('k');

    expect(excludedPaths, contains('${dir.path}/envelope_cache'));
    expect(excludedPaths, contains('${dir.path}/envelope_cache_invalidations'));
    expect(
      excludedPaths,
      contains('${dir.path}/envelope_cache_delete_intents'),
    );
    expect(excludedPaths, contains('${dir.path}/envelope_cache_fail_closed'));
  });

  test(
    'iOS backup exclusion failure does not hide a cached envelope',
    () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await cache.put('k', env('offline'));

    const channel = MethodChannel('app.planka/envelope_cache_backup');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      throw PlatformException(code: 'backup-exclusion-failed');
    });
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() {
      debugDefaultTargetPlatformOverride = null;
      messenger.setMockMethodCallHandler(channel, null);
    });

    expect((await cache.get('k'))!.item['name'], 'offline');
    },
  );

  test(
    'iOS backup exclusion failure skips cache writes but keeps fetched data',
    () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      const channel = MethodChannel('app.planka/envelope_cache_backup');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        throw PlatformException(code: 'backup-exclusion-failed');
      });
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() {
        debugDefaultTargetPlatformOverride = null;
        messenger.setMockMethodCallHandler(channel, null);
      });

      final fetched = await cache.fetchAndCache(
        'fresh',
        () async => env('fresh'),
      );
      final keyHash = sha256.convert(utf8.encode('fresh'));
      final cached = File('${dir.path}/envelope_cache/unscoped/$keyHash.json');

      expect(fetched.item['name'], 'fresh');
      expect(await cached.exists(), isFalse);
    },
  );

  test('cache directories are owner-only and every file is 0600', () async {
    if (Platform.isWindows) return;
    await cache.put('k', env('hello'));
    // A read creates the fail-closed root, which a successful delete does not.
    await cache.get('k');
    await cache.delete('other');

    // Every envelope root is checked, including the delete-intent and
    // fail-closed roots that delete writes beside the envelope files.
    final roots = dir
        .listSync(followLinks: false)
        .whereType<Directory>()
        .where((root) => p.basename(root.path).startsWith('envelope_'))
        .toList();
    expect(
      roots.map((root) => p.basename(root.path)),
      containsAll([
        'envelope_cache',
        'envelope_cache_delete_intents',
        'envelope_cache_fail_closed',
      ]),
    );
    for (final root in roots) {
      final entries = root.listSync(recursive: true, followLinks: false);
      expect(entries.whereType<File>(), isNotEmpty, reason: root.path);
      expect(
        FileStat.statSync(root.path).mode & 0x1FF,
        0x1C0,
        reason: root.path,
      );
      for (final entry in entries) {
        final mode = FileStat.statSync(entry.path).mode & 0x1FF;
        if (entry is Directory) {
          expect(mode, 0x1C0, reason: entry.path); // 0700
        } else if (entry is File) {
          expect(mode, 0x180, reason: entry.path); // 0600
        }
      }
    }
  });

  test(
    'an existing world-readable envelope is restricted on first use',
    () async {
      if (Platform.isWindows) return;
      final bucket = Directory('${dir.path}/envelope_cache/unscoped')
        ..createSync(recursive: true);
      final digest = sha256.convert(utf8.encode('k'));
      final legacy = File('${bucket.path}/$digest.json')
        ..writeAsStringSync(jsonEncode(env('hello').raw));
      await chmod('755', bucket.path);
      await chmod('644', legacy.path);

      expect((await cache.get('k'))?.item['name'], 'hello');

      expect(FileStat.statSync(bucket.path).mode & 0x1FF, 0x1C0);
      expect(FileStat.statSync(legacy.path).mode & 0x1FF, 0x180);
    },
  );

  test('the legacy sweep leaves a marker so later launches skip it', () async {
    if (Platform.isWindows) return;
    await cache.put('k', env('hello'));
    await restrictCacheTreeOnce(Directory('${dir.path}/envelope_cache'));

    final marker = File(
      '${dir.path}/envelope_cache/.cache-permissions-sweep-v1',
    );
    expect(marker.existsSync(), isTrue);
  });

  test('a later launch does not walk the legacy tree again', () async {
    if (Platform.isWindows) return;
    await cache.put('k', env('hello'));
    final bucket = Directory('${dir.path}/envelope_cache/unscoped');
    await restrictCacheTreeOnce(Directory('${dir.path}/envelope_cache'));
    final planted = File('${bucket.path}/planted.json')
      ..writeAsStringSync('{}');
    await chmod('644', planted.path);

    final relaunched = EnvelopeCache(directory: dir, lifecycle: lifecycle);
    resetCachePermissionProcessStateForTesting();
    await restrictCacheTreeOnce(Directory('${dir.path}/envelope_cache'));
    await relaunched.put('k', env('again'));

    expect(FileStat.statSync(planted.path).mode & 0x1FF, 0x1A4); // 0644
  });

  test(
    'a later launch restricts an unmarked bucket under a swept root',
    () async {
      if (!(Platform.isLinux || Platform.isMacOS)) return;
      const account = 'https://planka.example#unmarkedbucket';
      await cache.put('initial', env('initial'));

      final root = Directory('${dir.path}/envelope_cache');
      await restrictCacheTreeOnce(root);
      final bucket = Directory(
        '${root.path}/account-${sha256.convert(utf8.encode(account))}',
      )..createSync(recursive: true);
      final legacy = File('${bucket.path}/legacy.json')
        ..writeAsStringSync('{}');
      await chmod('755', bucket.path);
      await chmod('644', legacy.path);

      resetCachePermissionProcessStateForTesting();
      final relaunched = EnvelopeCache(directory: dir, lifecycle: lifecycle);
      await relaunched.put('$account-board', env('after launch'));

      expect(FileStat.statSync(bucket.path).mode & 0x1FF, 0x1C0);
      await restrictCacheTreeOnce(root);
      expect(FileStat.statSync(legacy.path).mode & 0x1FF, 0x180);
    },
  );

  test('a board write restricts the application support base', () async {
    if (!(Platform.isLinux || Platform.isMacOS)) return;
    await chmod('755', dir.path);

    await cache.put('k', env('hello'));

    expect(FileStat.statSync(dir.path).mode & 0x1FF, 0x1C0);
  });

  test(
    'a bucket whose chmod failed once is restricted by the next write',
    () async {
    if (!(Platform.isLinux || Platform.isMacOS)) return;
    const key = 'https://planka.example#u1-board';
    _forceModeAtPermissionCheck(
      (path) => path.startsWith('${dir.path}/envelope_cache/account-'),
      '0755',
    );
    final realChmod = chmodProcess;
    addTearDown(() => chmodProcess = realChmod);
    var failBucket = true;
    chmodProcess = (executable, arguments) async {
      final target = arguments.last;
        if (failBucket &&
            target.startsWith('${dir.path}/envelope_cache/account-')) {
        failBucket = false;
        return ProcessResult(0, 1, '', 'chmod: Operation not permitted');
      }
      return realChmod(executable, arguments);
    };

    expect(await cache.putReplacement(key, env('first')), isFalse);
    expect(await cache.putReplacement(key, env('second')), isTrue);

    final bucket = Directory('${dir.path}/envelope_cache')
        .listSync()
        .whereType<Directory>()
        .singleWhere((entry) => entry.path.contains('/account-'));
    expect(FileStat.statSync(bucket.path).mode & 0x1FF, 0x1C0);
    expect((await cache.get(key))!.item['name'], 'second');
    },
  );

  test(
    'a write to a prepared bucket does not wait behind a new bucket',
    () async {
    if (!(Platform.isLinux || Platform.isMacOS)) return;
    const first = 'https://planka.example#u1';
    const second = 'https://planka.example#u2';
    final secondBucket = 'account-${sha256.convert(utf8.encode(second))}';
    await cache.put('$first-board', env('first'));
    _forceModeAtPermissionCheck(
      (path) => path == '${dir.path}/envelope_cache/$secondBucket',
      '0755',
    );

    final realChmod = chmodProcess;
    final gate = Completer<void>();
    final blocked = Completer<void>();
    addTearDown(() {
      chmodProcess = realChmod;
      if (!gate.isCompleted) gate.complete();
    });
    chmodProcess = (executable, arguments) async {
      if (arguments.last.endsWith(secondBucket)) {
        if (!blocked.isCompleted) blocked.complete();
        await gate.future;
      }
      return realChmod(executable, arguments);
    };

    final pending = cache.put('$second-board', env('second'));
    await blocked.future.timeout(const Duration(seconds: 10));
    await cache
        .put('$first-board', env('first again'))
        .timeout(const Duration(seconds: 5));
    gate.complete();
    await pending;

    expect((await cache.get('$first-board'))!.item['name'], 'first again');
    expect((await cache.get('$second-board'))!.item['name'], 'second');
    },
  );

  test(
    'a bucket whose restriction and removal both fail is restricted by the next write',
    () async {
      if (!(Platform.isLinux || Platform.isMacOS)) return;
      const account = 'https://planka.example#bucketretry';
      final bucketName = 'account-${sha256.convert(utf8.encode(account))}';
      final bucket = Directory('${dir.path}/envelope_cache/$bucketName');
      _forceModeAtPermissionCheck((path) => path == bucket.path, '0755');
      final messages = <String>[];
      final previousDebugPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) messages.add(message);
      };
      addTearDown(() => debugPrint = previousDebugPrint);
      final realChmod = chmodProcess;
      addTearDown(() => chmodProcess = realChmod);
      var failing = true;
      chmodProcess = (executable, arguments) async {
        if (failing && arguments.last.endsWith(bucketName)) {
          // A file that appears during the failed restriction makes the bucket
          // non-empty, so the cleanup delete fails as well.
          File('${bucket.path}/late.json').writeAsStringSync('{}');
          return ProcessResult(0, 1, '', 'chmod: Operation not permitted');
        }
        return realChmod(executable, arguments);
      };

      await cache.put('$account-board', env('first'));
      expect(await cache.get('$account-board'), isNull);
      expect(
        messages.any(
          (message) =>
              message.contains('Envelope cache bucket cleanup failed') &&
              message.contains('\n#0 '),
        ),
        isTrue,
      );

      failing = false;
      await cache.put('$account-board', env('second'));

      expect((await cache.get('$account-board'))!.item['name'], 'second');
      expect(FileStat.statSync(bucket.path).mode & 0x1FF, 0x1C0);
      await restrictCacheTreeOnce(bucket.parent);
      expect(FileStat.statSync('${bucket.path}/late.json').mode & 0x1FF, 0x180);
    },
  );

  test('a purged bucket is restricted again when it is written', () async {
    if (!(Platform.isLinux || Platform.isMacOS)) return;
    const account = 'https://planka.example#purged';
    const key = '$account-board';
    await cache.put(key, env('before'));
    await cache.purgeAccount(account);
    lifecycle.completeRemoval(account);
    lifecycle.reopen(account);

    await cache.put(key, env('after'));

    final bucket = Directory(
      '${dir.path}/envelope_cache/account-${sha256.convert(utf8.encode(account))}',
    );
    expect((await cache.get(key))!.item['name'], 'after');
    expect(FileStat.statSync(bucket.path).mode & 0x1FF, 0x1C0);
  });

  test(
    'a purge also clears the auxiliary buckets before a marker write',
    () async {
      if (!(Platform.isLinux || Platform.isMacOS)) return;
      const account = 'https://planka.example#purgedmarkers';
      const key = '$account-board';
      await cache.put(key, env('before'));
      // A read prepares the auxiliary buckets for this account.
      await cache.get(key);
      await cache.purgeAccount(account);
      lifecycle.completeRemoval(account);
      lifecycle.reopen(account);

      await cache.delete(key);

      final sha = sha256.convert(utf8.encode(account));
      final intents = Directory(
        '${dir.path}/envelope_cache_delete_intents/account-$sha',
      );
      expect(intents.existsSync(), isTrue);
      expect(FileStat.statSync(intents.path).mode & 0x1FF, 0x1C0);
    },
  );
  test('concurrent first reads prepare a legacy bucket once', () async {
    if (!(Platform.isLinux || Platform.isMacOS)) return;
    const account = 'https://planka.example#concurrentsweep';
    final root = Directory('${dir.path}/envelope_cache');
    final bucket = Directory(
      '${root.path}/account-${sha256.convert(utf8.encode(account))}',
    )..createSync(recursive: true);
    final legacy = File('${bucket.path}/legacy.json')..writeAsStringSync('{}');
    await chmod('644', legacy.path);
    final boards = <String, File>{};
    for (var i = 0; i < 5; i++) {
      final key = '$account-board-$i';
      final digest = sha256.convert(utf8.encode(key));
      final file = File('${bucket.path}/$digest.json')
        ..writeAsStringSync(jsonEncode(env('board-$i').raw));
      await chmod('644', file.path);
      boards[key] = file;
    }
    final fresh = EnvelopeCache(
      directory: dir,
      lifecycle: AccountCacheLifecycle(),
    );

    final results = await Future.wait(boards.keys.map(fresh.get));

    expect(results, everyElement(isNotNull));
    expect(FileStat.statSync(bucket.path).mode & 0x1FF, 0x1C0);
    expect(FileStat.statSync(root.path).mode & 0x1FF, 0x1C0);
    for (final board in boards.values) {
      expect(FileStat.statSync(board.path).mode & 0x1FF, 0x180);
    }
    expect(FileStat.statSync(legacy.path).mode & 0x1FF, 0x1A4);
    expect(cacheBucketPreparationMarker(bucket).existsSync(), isFalse);

    await restrictCacheTreeOnce(root);
    expect(FileStat.statSync(legacy.path).mode & 0x1FF, 0x180);
    expect(cacheBucketPreparationMarker(bucket).existsSync(), isTrue);
  });

  test(
    'a board read does not wait for the background legacy root sweep',
    () async {
      if (!(Platform.isLinux || Platform.isMacOS)) return;
      const account = 'https://planka.example#backgroundrootsweep';
      const key = '$account-board';
      final lifecycle = AccountCacheLifecycle()..register(account);
      final root = Directory('${dir.path}/envelope_cache')..createSync();
      final accountBucket = Directory(
        '${root.path}/account-${sha256.convert(utf8.encode(account))}',
      )..createSync();
      final board = File(
        '${accountBucket.path}/${sha256.convert(utf8.encode(key))}.json',
      )..writeAsStringSync(jsonEncode(env('offline').raw));
      final unrelated = File('${accountBucket.path}/legacy.json')
        ..writeAsStringSync('{}');
      await chmod('644', board.path);
      await chmod('644', unrelated.path);

      final entered = Completer<void>();
      final release = Completer<void>();
      var released = false;
      final previousChmod = chmodProcess;
      chmodProcess = (executable, arguments) async {
        if (arguments.contains(unrelated.path)) {
          if (!entered.isCompleted) entered.complete();
          await release.future;
        }
        return previousChmod(executable, arguments);
      };
      addTearDown(() {
        chmodProcess = previousChmod;
        if (!released) release.complete();
      });

      final sweep = restrictCacheTreeOnce(root);
      await entered.future;
      final read = EnvelopeCache(directory: dir, lifecycle: lifecycle).get(key);
      final completedBeforeSweep = await Future.any<bool>([
        read.then((_) => true, onError: (Object _, StackTrace _) => false),
        Future<void>.delayed(const Duration(seconds: 2)).then(
          (_) => false,
        ),
      ]);
      final markedBeforeSweep = cacheBucketPreparationMarker(accountBucket)
          .existsSync();
      final boardMode = FileStat.statSync(board.path).mode & 0x1FF;
      release.complete();
      released = true;
      await sweep;

      expect(completedBeforeSweep, isTrue);
      expect((await read)?.item['name'], 'offline');
      expect(boardMode, 0x180);
      expect(markedBeforeSweep, isFalse);
      expect(cacheBucketPreparationMarker(accountBucket).existsSync(), isTrue);
      expect(FileStat.statSync(root.path).mode & 0x1FF, 0x1C0);
      expect(FileStat.statSync(accountBucket.path).mode & 0x1FF, 0x1C0);
    },
  );

  test('a failed legacy root sweep remains failed for this process', () async {
    if (!(Platform.isLinux || Platform.isMacOS)) return;
    final root = Directory('${dir.path}/envelope_cache')..createSync();
    final bucket = Directory('${root.path}/unscoped')..createSync();
    final legacy = File('${bucket.path}/legacy.json')..writeAsStringSync('{}');
    await chmod('644', legacy.path);

    var rootWalks = 0;
    final previousObserver = cacheTreeSweepObserver;
    cacheTreeSweepObserver = (path) {
      if (path == root.path) rootWalks++;
    };
    addTearDown(() => cacheTreeSweepObserver = previousObserver);
    var failedChmods = 0;
    final previousChmod = chmodProcess;
    chmodProcess = (executable, arguments) async {
      if (arguments.contains(legacy.path)) {
        failedChmods++;
        return ProcessResult(0, 1, '', 'chmod denied');
      }
      return previousChmod(executable, arguments);
    };
    addTearDown(() => chmodProcess = previousChmod);

    await expectLater(
      restrictCacheTreeOnce(root),
      throwsA(isA<CachePermissionException>()),
    );
    expect(failedChmods, 1);
    await expectLater(
      restrictCacheTreeOnce(root),
      throwsA(isA<CachePermissionException>()),
    );
    expect(failedChmods, 1);
    expect(rootWalks, 1);
    expect(FileStat.statSync(legacy.path).mode & 0x1FF, 0x1A4);
    expect(
      File('${root.path}/.cache-permissions-sweep-v1').existsSync(),
      isFalse,
    );
  });

  test('a failed write is logged and reported as not written', () async {
    if (Platform.isWindows) return;
    await chmod('755', dir.path);
    final messages = <String>[];
    final previousDebugPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) messages.add(message);
    };
    addTearDown(() => debugPrint = previousDebugPrint);
    final realChmod = chmodProcess;
    addTearDown(() => chmodProcess = realChmod);
    chmodProcess = (executable, arguments) async =>
        ProcessResult(0, 1, '', 'chmod: Operation not permitted');

    final written = await cache.putReplacement('k', env('hello'));

    expect(written, isFalse);
    expect(messages, contains(startsWith('Envelope cache write failed: ')));
  });

  test(
    'a failed deletion intent is logged before the fallback is written',
    () async {
      if (Platform.isWindows) return;
      const key = 'intent-write-failure';
      await cache.put(key, env('stale'));
      final intentPath = p.join(
        dir.path,
        'envelope_cache_delete_intents',
        'unscoped',
        '${sha256.convert(utf8.encode(key))}.pending',
      );
      await Directory(intentPath).create(recursive: true);

      final messages = <String>[];
      final previousDebugPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) messages.add(message);
      };
      addTearDown(() => debugPrint = previousDebugPrint);

      await cache.delete(key);

      expect(
        messages,
        contains(startsWith('Envelope cache deletion intent write failed: ')),
      );
      expect(await cache.get(key), isNull);
    },
  );

  test('a failed read is logged and still reads as a miss', () async {
    if (Platform.isWindows) return;
    await cache.put('k', env('hello'));
    await chmod('755', dir.path);
    final cold = EnvelopeCache(
      directory: dir,
      lifecycle: AccountCacheLifecycle(),
    );
    final messages = <String>[];
    final previousDebugPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) messages.add(message);
    };
    addTearDown(() => debugPrint = previousDebugPrint);
    final realChmod = chmodProcess;
    addTearDown(() => chmodProcess = realChmod);
    chmodProcess = (executable, arguments) async =>
        ProcessResult(0, 1, '', 'chmod: Operation not permitted');

    expect(await cold.get('k'), isNull);

    expect(messages, contains(startsWith('Envelope cache read failed: ')));
  });

  test('get returns null on a miss and on a corrupt entry', () async {
    expect(await cache.get('missing'), isNull);
    final encoded = base64Url.encode(utf8.encode('bad'));
    File('${dir.path}/envelope_cache/$encoded.json')
      ..createSync(recursive: true)
      ..writeAsStringSync('not json');
    expect(await cache.get('bad'), isNull);
  });

  test(
    'round-trips real account-shaped keys containing a server URL',
    () async {
      const key = 'https://planka.example.com#u1-board-42';
      await cache.put(key, env('board'));
      expect((await cache.get(key))!.item['name'], 'board');
    },
  );

  test('token canaries do not enter envelope files or metadata', () async {
    const token = 'envelope-secret-token-canary';
    registerSecret(token);
    const key = 'https://planka.example#user-projects';
    await cache.put(key, env(token));

    final files = <File>[];
    await for (final entry in dir.list(recursive: true, followLinks: false)) {
      if (entry is File) files.add(entry);
    }
    final encoded = base64Url.encode(utf8.encode(token));
    for (final file in files) {
      final contents = await file.readAsString();
      expect(contents, isNot(contains(token)));
      expect(contents, isNot(contains(encoded)));
      expect(file.path, isNot(contains(token)));
      expect(file.path, isNot(contains(encoded)));
    }
  });

  test('fetchOrCached serves the fetch result and caches it', () async {
    final got = await cache.fetchOrCached('k', () async => env('fresh'));
    expect(got.item['name'], 'fresh');
    expect((await cache.get('k'))!.item['name'], 'fresh');
  });

  test('fetchOrCached falls back to the cached copy on failure', () async {
    await cache.put('k', env('stale'));
    final got = await cache.fetchOrCached(
      'k',
      () async => throw Exception('offline'),
    );
    expect(got.item['name'], 'stale');
  });

  test('fetchOrCached rethrows when there is no cached copy', () async {
    expect(
      cache.fetchOrCached('k', () async => throw Exception('offline')),
      throwsException,
    );
  });

  test('fetchAndCache caches the fetch result without falling back', () async {
    await cache.put('k', env('stale'));
    final got = await cache.fetchAndCache('k', () async => env('fresh'));
    expect(got.item['name'], 'fresh');
    expect((await cache.get('k'))!.item['name'], 'fresh');
  });

  test(
    'fetchAndCache rethrows on failure and leaves the cache untouched',
    () async {
      await cache.put('k', env('stale'));
      await expectLater(
        cache.fetchAndCache('k', () async => throw Exception('offline')),
        throwsException,
      );
      expect((await cache.get('k'))!.item['name'], 'stale');
    },
  );

  test(
    'deleting an envelope invalidates current and legacy representations',
    () async {
      const account = 'https://planka.example#user';
      const otherAccount = 'https://planka.example#user2';
      final key = '$account-projects';
      final otherKey = '$otherAccount-projects';
      final stale = env('stale');
      await cache.put(key, stale);
      await cache.put(otherKey, env('other'));

      final legacy =
          File(
              '${dir.path}/envelope_cache/${base64Url.encode(utf8.encode(key))}.json',
            )
            ..createSync(recursive: true)
            ..writeAsStringSync(jsonEncode(stale.raw));

      await cache.delete(key);

      expect(await cache.get(key), isNull);
      final cold = EnvelopeCache(directory: dir);
      expect(await cold.get(key), isNull);
      expect((await cold.get(otherKey))!.item['name'], 'other');
      expect(await legacy.exists(), isFalse);
    },
  );

  test('purges one account by its complete decoded key prefix', () async {
    const account = 'https://planka.example#user';
    const substringAccount = 'https://planka.example#user2';
    final accountKey = '$account-projects';
    final otherKey = '$substringAccount-projects';
    final accountDetailKey = '$account-project-42';
    final exactAccountKey = account;

    await cache.put(accountKey, env('account'));
    await cache.put(otherKey, env('substring'));
    await cache.put(accountDetailKey, env('detail'));
    await cache.put(exactAccountKey, env('exact'));

    await cache.purgeAccount(account);

    final cold = EnvelopeCache(directory: dir);

    expect(await cold.get(accountKey), isNull);
    expect(await cold.get(accountDetailKey), isNull);
    expect((await cold.get(otherKey))!.item['name'], 'substring');
    expect((await cold.get(exactAccountKey))!.item['name'], 'exact');

    final reconstructed = EnvelopeCache(directory: dir);
    expect(await reconstructed.get(accountKey), isNull);
    expect(await reconstructed.get(accountDetailKey), isNull);
    expect((await reconstructed.get(otherKey))!.item['name'], 'substring');
    expect((await reconstructed.get(exactAccountKey))!.item['name'], 'exact');
  });

  test('account purge reports a target that cannot be deleted', () async {
    const account = 'https://planka.example#user';
    const otherAccount = 'https://planka.example#user2';
    final blockedKey = '$account-projects';
    final otherKey = '$otherAccount-projects';
    await cache.put(blockedKey, env('blocked'));
    await cache.put(otherKey, env('other'));

    // Seed the legacy filename so the test exercises upgrade-time purge
    // verification rather than a path that the new writer no longer creates.
    final encoded = base64Url.encode(utf8.encode(blockedKey));
    final blockedFile = File('${dir.path}/envelope_cache/$encoded.json');
    await blockedFile.create(recursive: true);
    await blockedFile.writeAsString('legacy');
    await blockedFile.delete();
    final blockedDirectory = Directory(blockedFile.path);
    await blockedDirectory.create();
    await File('${blockedDirectory.path}/still-present').writeAsString('x');

    await expectLater(cache.purgeAccount(account), throwsException);
    expect(await blockedDirectory.exists(), isTrue);
    expect((await cache.get(otherKey))!.item['name'], 'other');
  });

  test(
    'default account purge reports a directory at a legacy envelope filename',
    () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      const account = 'https://planka.example#legacy-filename-directory';
      final support = Directory(
        p.join(pathFixtures.path, 'legacy-filename-directory-support-$pid'),
      )..createSync(recursive: true);
      final envelopeRoot = Directory(
        p.join(support.path, 'envelope_cache'),
      )..createSync();
      final key = '$account-projects';
      final encoded = base64Url.encode(utf8.encode(key));
      final blockedDirectory = Directory(
        p.join(envelopeRoot.path, '$encoded.json'),
      )..createSync();
      final unrelated = File(p.join(blockedDirectory.path, 'unrelated.txt'))
        ..writeAsStringSync('keep');

      final realFallbackDirectory = cacheFallbackDirectory;
      final realOwnershipProcess = cacheOwnershipProcess;
      addTearDown(() {
        cacheFallbackDirectory = realFallbackDirectory;
        cacheOwnershipProcess = realOwnershipProcess;
        resetCachePermissionProcessStateForTesting();
      });
      cacheFallbackDirectory = (appName) async =>
          Directory(p.join(pathFixtures.path, 'absent-purge-fallback-$pid'));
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

      final defaultCache = EnvelopeCache(
        lifecycle: AccountCacheLifecycle(),
      );

      await expectLater(
        defaultCache.purgeAccount(account),
        throwsA(isA<CachePurgeException>()),
      );

      expect(await blockedDirectory.exists(), isTrue);
      expect(await unrelated.readAsString(), 'keep');
    },
  );

  test(
    'a failed current envelope deletion blocks stale fallback',
    () async {
      if (Platform.isWindows) return;
      const account = 'https://planka.example#delete-failure';
      const otherAccount = 'https://planka.example#other-delete-failure';
      final key = '$account-projects';
      final otherKey = '$otherAccount-projects';
      await cache.put(key, env('current-stale'));
      await cache.put(otherKey, env('other'));

      final accountHash = sha256.convert(utf8.encode(account));
      final keyHash = sha256.convert(utf8.encode(key));
      final current = File(
        '${dir.path}/envelope_cache/account-$accountHash/$keyHash.json',
      );
      await chmod('0555', current.parent.path);

      try {
        await expectLater(
          cache.delete(key),
          throwsA(isA<CachePurgeException>()),
        );
        expect(await cache.get(key), isNull);
        final cold = EnvelopeCache(directory: dir);
        expect(await cold.get(key), isNull);
        expect((await cold.get(otherKey))!.item['name'], 'other');
      } finally {
        await chmod('0755', current.parent.path);
      }

      await cache.delete(key);
      expect(await cache.get(key), isNull);
    },
  );

  test(
    'legacy envelope deletion restricts the root and removes stale data',
    () async {
      if (Platform.isWindows) return;
      const account = 'https://planka.example#legacy-delete';
      const otherAccount = 'https://planka.example#other-legacy-delete';
      final key = '$account-projects';
      final otherKey = '$otherAccount-projects';
      await cache.put(key, env('current-stale'));
      await cache.put(otherKey, env('other'));

      final accountHash = sha256.convert(utf8.encode(account));
      final keyHash = sha256.convert(utf8.encode(key));
      final current = File(
        '${dir.path}/envelope_cache/account-$accountHash/$keyHash.json',
      );
      final legacy = File(
        '${dir.path}/envelope_cache/${base64Url.encode(utf8.encode(key))}.json',
      );
      await current.delete();
      await legacy.writeAsString(jsonEncode(env('legacy-stale').raw));
      await chmod('0555', '${dir.path}/envelope_cache');

      try {
        await cache.delete(key);
        expect(
          FileStat.statSync('${dir.path}/envelope_cache').mode & 0x1FF,
          0x1C0,
        );
        expect(await cache.get(key), isNull);
        final cold = EnvelopeCache(directory: dir);
        expect(await cold.get(key), isNull);
        expect((await cold.get(otherKey))!.item['name'], 'other');
        expect(await legacy.exists(), isFalse);
      } finally {
        await chmod('0755', '${dir.path}/envelope_cache');
      }
    },
  );

  test(
    'combined delete and invalidation failures fail closed live and cold',
    () async {
      if (Platform.isWindows) return;
      const account = 'https://planka.example#combined-delete-failure';
      const otherAccount = 'https://planka.example#other-combined-failure';
      final key = '$account-projects';
      final otherKey = '$otherAccount-projects';
      await cache.put(key, env('stale'));
      await cache.put(otherKey, env('other'));

      final accountHash = sha256.convert(utf8.encode(account));
      final keyHash = sha256.convert(utf8.encode(key));
      final current = File(
        '${dir.path}/envelope_cache/account-$accountHash/$keyHash.json',
      );
      final invalidations = Directory(
        '${dir.path}/envelope_cache_invalidations/account-$accountHash',
      );
      final deletionIntents = Directory(
        '${dir.path}/envelope_cache_delete_intents/account-$accountHash',
      );
      await invalidations.create(recursive: true);
      await deletionIntents.create(recursive: true);

      // The delete and marker write fail independently. The durable delete
      // intent written before either operation is the cold fail-closed path.
      await chmod('0555', current.parent.path);
      await chmod('0555', invalidations.path);
      await chmod('0555', deletionIntents.path);
      try {
        await expectLater(
          cache.delete(key),
          throwsA(isA<CachePurgeException>()),
        );
        expect(await current.exists(), isTrue);
        expect(await cache.get(key), isNull);

        final cold = EnvelopeCache(directory: dir);
        expect(await cold.get(key), isNull);
        expect((await cold.get(otherKey))!.item['name'], 'other');
      } finally {
        await chmod('0755', current.parent.path);
        await chmod('0755', invalidations.path);
        await chmod('0755', deletionIntents.path);
      }

      await cache.delete(key);
      expect(await cache.get(key), isNull);
      final reconstructed = EnvelopeCache(directory: dir);
      expect(await reconstructed.get(key), isNull);
      expect((await reconstructed.get(otherKey))!.item['name'], 'other');
    },
  );

  for (final marker in const ['pending', 'failed', 'invalidated']) {
    test('a blocked .$marker marker fails closed live and cold', () async {
        if (Platform.isWindows) return;
        final account = 'https://planka.example#blocked-$marker-marker';
        final otherAccount =
            'https://planka.example#other-blocked-$marker-marker';
        final key = '$account-projects';
        final otherKey = '$otherAccount-projects';
        await cache.put(key, env('stale'));
        await cache.put(otherKey, env('other'));

        final accountHash = sha256.convert(utf8.encode(account));
        final keyHash = sha256.convert(utf8.encode(key));
        final current = File(
          '${dir.path}/envelope_cache/account-$accountHash/$keyHash.json',
        );
        final markerPaths = <String, File>{
          'pending': File(
            '${dir.path}/envelope_cache_delete_intents/account-$accountHash/$keyHash.pending',
          ),
          'failed': File(
            '${dir.path}/envelope_cache_fail_closed/account-$accountHash/$keyHash.failed',
          ),
          'invalidated': File(
            '${dir.path}/envelope_cache_invalidations/account-$accountHash/$keyHash.invalidated',
          ),
        };
        final blocked = Directory(markerPaths[marker]!.path);
        await blocked.create(recursive: true);
        await chmod('0555', current.parent.path);

        try {
          await expectLater(
            cache.delete(key),
            throwsA(isA<CachePurgeException>()),
          );
          // The target remains, while any regular fallback markers are
          // removed so the non-file path under test is the only obstruction.
          for (final entry in markerPaths.entries) {
            if (entry.key == marker) continue;
            if (await entry.value.exists()) await entry.value.delete();
          }

          expect(await current.exists(), isTrue);
          for (final entry in markerPaths.entries) {
            expect(
            await FileSystemEntity.type(entry.value.path, followLinks: false),
              entry.key == marker
                  ? FileSystemEntityType.directory
                  : FileSystemEntityType.notFound,
            );
          }
          expect(await cache.get(key), isNull);

          final cold = EnvelopeCache(directory: dir);
          expect(await cold.get(key), isNull);
          expect((await cold.get(otherKey))!.item['name'], 'other');
        } finally {
          await chmod('0755', current.parent.path);
        }
    });
  }

  test(
    'purge blocks new writes and drains an admitted fetch before cold purge',
    () async {
      const account = 'https://planka.example#user';
      final key = '$account-projects';
      final gate = Completer<void>();
      final pending = cache.fetchOrCached(key, () async {
        await gate.future;
        return env('late');
      });

      final purge = cache.purgeAccount(account);
      expect(
        cache.put(key, env('new')),
        throwsA(isA<AccountCacheClosedException>()),
      );

      gate.complete();
      await expectLater(pending, throwsA(isA<AccountCacheClosedException>()));
      await purge;

      final cold = EnvelopeCache(
        directory: dir,
        lifecycle: AccountCacheLifecycle(),
      );
      expect(await cold.get(key), isNull);
    },
  );

  test(
    'a direct envelope put crossing removal cannot commit after the barrier',
    () async {
      const account = 'https://planka.example#direct-put';
      const otherAccount = 'https://planka.example#other';
      final key = '$account-projects';
      final otherKey = '$otherAccount-projects';
      await cache.put(otherKey, env('other'));

      final pending = cache.put(key, env('late'));
      final removal = cache.purgeAccount(account);

      await expectLater(pending, throwsA(isA<AccountCacheClosedException>()));
      await removal;

      expect((await cache.get(otherKey))!.item['name'], 'other');
      final cold = EnvelopeCache(directory: dir);
      expect(await cold.get(key), isNull);
      expect((await cold.get(otherKey))!.item['name'], 'other');
    },
  );
  test(
    'the default board cache lives under support, never temporary',
    () async {
    TestWidgetsFlutterBinding.ensureInitialized();
      final sandbox =
          await Directory(
      p.join(Directory.current.path, '.dart_tool', 'cache-tests'),
              )
              .create(recursive: true)
              .then((base) => base.createTemp('envelope_base'));
    addTearDown(() => sandbox.delete(recursive: true));
    final support = Directory(p.join(sandbox.path, 'support'))..createSync();
    final temporary = Directory(p.join(sandbox.path, 'temporary'))
      ..createSync();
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
    final defaultCache = EnvelopeCache(lifecycle: AccountCacheLifecycle());

    await defaultCache.put('k', env('hello'));

    expect(
      Directory(p.join(support.path, 'envelope_cache')).existsSync(),
      isTrue,
    );
    expect(temporary.listSync(recursive: true), isEmpty);
    },
  );

  test(
    'account removal skips preparing an absent Linux cache under an unsafe home',
    () async {
      if (!Platform.isLinux) return;
      final home = Directory(
        p.join(pathFixtures.path, 'unsafe-home-$pid'),
      )..createSync(recursive: true);
      addTearDown(() => home.delete(recursive: true));
      await chmod('0775', home.path);

      final realHomeDirectory = homeDirectory;
      final realXdgDataHomePath = linuxXdgDataHomePath;
      final realFallbackDirectory = cacheFallbackDirectory;
      final realNsswitchConfiguration = cacheNsswitchConfiguration;
      addTearDown(() {
        homeDirectory = realHomeDirectory;
        linuxXdgDataHomePath = realXdgDataHomePath;
        cacheFallbackDirectory = realFallbackDirectory;
        cacheNsswitchConfiguration = realNsswitchConfiguration;
      });
      homeDirectory = () => home.path;
      linuxXdgDataHomePath = () => p.join(home.path, '.local', 'share');
      cacheFallbackDirectory = originalFallbackDirectory;
      cacheNsswitchConfiguration = () async =>
          'passwd: files sss\ngroup: files sss\n';

      const appName = 'app.planka.planka_app';
      final support = Directory(
        p.join(home.path, '.local', 'share', appName),
      );
      final fallback = await cacheFallbackDirectory(appName);
      expect(fallback.path, p.join(home.path, '.cache', appName));
      expect(support.existsSync(), isFalse);
      expect(fallback.existsSync(), isFalse);

      final removing = EnvelopeCache(lifecycle: AccountCacheLifecycle());
      await removing.purgeAccount('https://planka.example#unsafe-home');

      expect(support.existsSync(), isFalse);
      expect(fallback.existsSync(), isFalse);
    },
  );

  test(
    'account removal inspects a fallback after its home becomes shared',
    () async {
      if (!Platform.isLinux) return;
      const accountA = 'https://planka.example#shared-fallback-a';
      const accountB = 'https://planka.example#shared-fallback-b';
      final home = Directory(
        p.join(pathFixtures.path, 'shared-fallback-purge-home-$pid'),
      )..createSync(recursive: true);
      final realHomeDirectory = homeDirectory;
      final realPlatform = cachePlatformName;
      final realXdgDataHomePath = linuxXdgDataHomePath;
      final realFallbackDirectory = cacheFallbackDirectory;
      final realNsswitchConfiguration = cacheNsswitchConfiguration;
      final realOwnershipProcess = cacheOwnershipProcess;
      addTearDown(() {
        homeDirectory = realHomeDirectory;
        cachePlatformName = realPlatform;
        linuxXdgDataHomePath = realXdgDataHomePath;
        cacheFallbackDirectory = realFallbackDirectory;
        cacheNsswitchConfiguration = realNsswitchConfiguration;
        cacheOwnershipProcess = realOwnershipProcess;
        resetCachePermissionProcessStateForTesting();
      });
      cachePlatformName = () => 'linux';
      homeDirectory = () => home.path;
      linuxXdgDataHomePath = () => p.join(home.path, '.local', 'share');
      cacheFallbackDirectory = originalFallbackDirectory;
      cacheNsswitchConfiguration = () async =>
          'passwd: files sss\ngroup: files sss\n';
      resetCachePermissionProcessStateForTesting();

      const appName = 'app.planka.planka_app';
      final fallback = await cacheFallbackDirectory(appName);
      final envelopeRoot = Directory(
        p.join(fallback.path, 'envelope_cache'),
      )..createSync(recursive: true);
      final bucketA = Directory(
        p.join(
          envelopeRoot.path,
          'account-${sha256.convert(utf8.encode(accountA))}',
        ),
      )..createSync();
      final keyA = '$accountA-projects';
      final fileA = File(
        p.join(bucketA.path, '${sha256.convert(utf8.encode(keyA))}.json'),
      )..writeAsStringSync('{"account":"A"}');
      final bucketB = Directory(
        p.join(
          envelopeRoot.path,
          'account-${sha256.convert(utf8.encode(accountB))}',
        ),
      )..createSync();
      final keyB = '$accountB-projects';
      final fileB = File(
        p.join(bucketB.path, '${sha256.convert(utf8.encode(keyB))}.json'),
      )..writeAsStringSync('{"account":"B"}');
      await chmod('0775', home.path);

      await EnvelopeCache(lifecycle: AccountCacheLifecycle()).purgeAccount(
        accountA,
      );

      expect(await bucketA.exists(), isFalse);
      expect(await bucketB.exists(), isTrue);
      expect(await fileB.readAsString(), '{"account":"B"}');
      expect(await fileA.exists(), isFalse);
    },
  );

  test(
    'account removal clears a legacy bucket after a failed migration',
    () async {
      if (!(Platform.isLinux || Platform.isMacOS)) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      const account = 'https://planka.example#failed-migration-purge';
      final key = '$account-projects';
      final testHome = Directory(
        p.join(Directory.current.path, '.dart_tool', 'cache-tests'),
      )..createSync(recursive: true);
      final sharedRoot = await testHome.createTemp('envelope_failed_migration');
      addTearDown(() => sharedRoot.delete(recursive: true));
      final shared = Directory(p.join(sharedRoot.path, 'support'))
        ..createSync();
      final fallback = Directory(
        p.join(testHome.path, 'failed-migration-fallback-$pid'),
      );
      addTearDown(() {
        if (fallback.existsSync()) fallback.deleteSync(recursive: true);
      });
      final accountHash = sha256.convert(utf8.encode(account));
      final keyHash = sha256.convert(utf8.encode(key));
      final bucket = Directory(
        p.join(shared.path, 'envelope_cache', 'account-$accountHash'),
      )..createSync(recursive: true);
      final source = File(p.join(bucket.path, '$keyHash.json'))
        ..writeAsStringSync('{"item":{"id":"1","name":"stale"}}');
      final realFallback = cacheFallbackDirectory;
      final realOwnership = cacheOwnershipProcess;
      final realSharedRoots = cacheSharedTemporaryRoots;
      addTearDown(() {
        cacheFallbackDirectory = realFallback;
        cacheOwnershipProcess = realOwnership;
        cacheSharedTemporaryRoots = realSharedRoots;
      });
      cacheSharedTemporaryRoots = () => [sharedRoot.path];
      cacheFallbackDirectory = (appName) async => fallback;
      final uid = (await Process.run('id', ['-u'])).stdout as String;
      var failNextStat = true;
      cacheOwnershipProcess = (executable, arguments) async {
        if (executable == 'id') return ProcessResult(0, 0, uid, '');
        if (executable == 'stat' && failNextStat) {
          failNextStat = false;
          return ProcessResult(0, 1, '', 'temporary stat failure');
        }
        return realOwnership(executable, arguments);
      };
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        return call.method == 'getApplicationSupportDirectory'
            ? shared.path
            : null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final removing = EnvelopeCache(lifecycle: AccountCacheLifecycle());

      expect(await removing.get(key), isNull);
      expect(source.existsSync(), isTrue);

      await removing.purgeAccount(account);

      expect(source.existsSync(), isFalse);
      expect(
        File(
          p.join(
            fallback.path,
            'envelope_cache',
            'account-$accountHash',
            '$keyHash.json',
          ),
        ).existsSync(),
        isFalse,
      );
      cacheOwnershipProcess = realOwnership;
      final cold = EnvelopeCache(lifecycle: AccountCacheLifecycle());
      expect(await cold.get(key), isNull);
    },
  );

  test(
    'account removal waits for an in-flight startup board migration',
    () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      const account = 'https://planka.example#migration-removal-race';
      final key = '$account-projects';
      final testHome = Directory(
        p.join(Directory.current.path, '.dart_tool', 'cache-tests'),
      )..createSync(recursive: true);
      final root = await testHome.createTemp('envelope_migration_removal_race');
      addTearDown(() => root.delete(recursive: true));
      final home = Directory(p.join(root.path, 'home'))..createSync();
      final dataHome = Directory(p.join(root.path, 'shared-data'))
        ..createSync();
      await chmod('0777', dataHome.path);
      final shared = Directory(
        p.join(dataHome.path, 'app.planka.planka_app'),
      )..createSync();
      final sourceRoot = Directory(p.join(shared.path, 'envelope_cache'))
        ..createSync();
      final source = File(
        p.join(sourceRoot.path, '${base64Url.encode(utf8.encode(key))}.json'),
      )..writeAsStringSync(jsonEncode(env('migrating').raw));
      final fallback = Directory(
        p.join(testHome.path, 'migration-removal-fallback-$pid'),
      );
      addTearDown(() {
        if (fallback.existsSync()) fallback.deleteSync(recursive: true);
      });

      final realPlatform = cachePlatformName;
      final realHome = homeDirectory;
      final realXdg = linuxXdgDataHomePath;
      final realFallback = cacheFallbackDirectory;
      final realMigrationRead = cacheSharedSupportMigrationReadBytes;
      final realMutationStartObserver = cacheSupportMutationStartObserver;
      addTearDown(() {
        cachePlatformName = realPlatform;
        homeDirectory = realHome;
        linuxXdgDataHomePath = realXdg;
        cacheFallbackDirectory = realFallback;
        cacheSharedSupportMigrationReadBytes = realMigrationRead;
        cacheSupportMutationStartObserver = realMutationStartObserver;
        resetCachePermissionProcessStateForTesting();
      });
      cachePlatformName = () => 'linux';
      homeDirectory = () => home.path;
      linuxXdgDataHomePath = () => dataHome.path;
      cacheFallbackDirectory = (_) async => fallback;
      resetCachePermissionProcessStateForTesting();
      final mutationStarts = <String>[];
      cacheSupportMutationStartObserver = mutationStarts.add;
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        return call.method == 'getApplicationSupportDirectory'
            ? shared.path
            : null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final sourceOpened = Completer<void>();
      final releaseRead = Completer<void>();
      addTearDown(() {
        if (!releaseRead.isCompleted) releaseRead.complete();
      });
      cacheSharedSupportMigrationReadBytes = (file) async {
        if (file.path != source.path) return file.readAsBytes();
        final handle = await file.open();
        if (!sourceOpened.isCompleted) sourceOpened.complete();
        try {
          await releaseRead.future;
          return await handle.read(await handle.length());
        } finally {
          await handle.close();
        }
      };

      final migration = prepareCacheSupportDirectory();
      await sourceOpened.future.timeout(const Duration(seconds: 5));
      final removing = EnvelopeCache(lifecycle: AccountCacheLifecycle());
      var removalFinished = false;
      final removal = removing.purgeAccount(account).then((_) {
        removalFinished = true;
      });
      await Future<void>.delayed(Duration.zero);
      expect(removalFinished, isFalse);
      expect(mutationStarts, ['shared-support-migration']);

      releaseRead.complete();
      expect((await migration).path, fallback.path);
      await removal;
      expect(mutationStarts, [
        'shared-support-migration',
        'legacy-board-purge',
      ]);
      expect(source.existsSync(), isFalse);
      final cold = EnvelopeCache(lifecycle: AccountCacheLifecycle());
      expect(await cold.get(key), isNull);
    },
  );

  test('a failed shared migration is retried on the next read', () async {
      if (!(Platform.isLinux || Platform.isMacOS)) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      const account = 'https://planka.example#failed-migration-memo';
      final key = '$account-projects';
      final testHome = Directory(
        p.join(Directory.current.path, '.dart_tool', 'cache-tests'),
      )..createSync(recursive: true);
      final sharedRoot = await testHome.createTemp('envelope_failed_memo');
      addTearDown(() => sharedRoot.delete(recursive: true));
      final shared = Directory(p.join(sharedRoot.path, 'support'))..createSync();
      final fallback = Directory(
        p.join(testHome.path, 'failed-memo-fallback-$pid'),
      );
      addTearDown(() {
        if (fallback.existsSync()) fallback.deleteSync(recursive: true);
      });
      final bucket = Directory(
        p.join(
          shared.path,
          'envelope_cache',
          'account-${sha256.convert(utf8.encode(account))}',
        ),
      )..createSync(recursive: true);
      File(p.join(bucket.path, 'legacy.json')).writeAsStringSync('{}');

      final realFallback = cacheFallbackDirectory;
      final realOwnership = cacheOwnershipProcess;
      final realSharedRoots = cacheSharedTemporaryRoots;
      addTearDown(() {
        cacheFallbackDirectory = realFallback;
        cacheOwnershipProcess = realOwnership;
        cacheSharedTemporaryRoots = realSharedRoots;
      });
      cacheSharedTemporaryRoots = () => [sharedRoot.path];
      cacheFallbackDirectory = (appName) async => fallback;
      var ownershipCalls = 0;
      cacheOwnershipProcess = (executable, arguments) async {
        ownershipCalls++;
        if (executable == 'id') return ProcessResult(0, 0, '12345', '');
        return ProcessResult(0, 1, '', 'stat denied');
      };
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        return call.method == 'getApplicationSupportDirectory'
            ? shared.path
            : null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final previousDebugPrint = debugPrint;
      final messages = <String>[];
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) messages.add(message);
      };
      addTearDown(() => debugPrint = previousDebugPrint);
      final reader = EnvelopeCache(lifecycle: AccountCacheLifecycle());

      expect(await reader.get(key), isNull);
      expect(ownershipCalls, greaterThan(0));
      final migrationFailures = messages.where(
        (message) => message.startsWith('shared cache migration incomplete'),
      );
      expect(migrationFailures, hasLength(1));
      expect(migrationFailures.single, contains(shared.path));
      expect(File(p.join(bucket.path, 'legacy.json')).existsSync(), isTrue);

      final callsAfterFailure = ownershipCalls;
      expect(await reader.get('$key-retry'), isNull);
      expect(ownershipCalls, greaterThan(callsAfterFailure));
      expect(
        File(
          p.join(
            fallback.path,
            'envelope_cache',
            'account-${sha256.convert(utf8.encode(account))}',
            'legacy.json',
          ),
        ).existsSync(),
        isFalse,
      );
  });

  test(
    'account removal purges both roots after marker migration fails',
    () async {
    if (!(Platform.isLinux || Platform.isMacOS)) return;
    TestWidgetsFlutterBinding.ensureInitialized();
    const account = 'https://planka.example#marker-migration-gate';
    final key = '$account-projects';
    final testHome = Directory(
      p.join(Directory.current.path, '.dart_tool', 'cache-tests'),
    )..createSync(recursive: true);
    final sharedRoot = await testHome.createTemp('envelope_marker_migration');
    addTearDown(() => sharedRoot.delete(recursive: true));
      final shared = Directory(p.join(sharedRoot.path, 'support'))
        ..createSync();
    final fallback = Directory(
      p.join(testHome.path, 'marker-migration-fallback-$pid'),
    );
    addTearDown(() {
      if (fallback.existsSync()) fallback.deleteSync(recursive: true);
    });
    final accountHash = sha256.convert(utf8.encode(account));
    final keyHash = sha256.convert(utf8.encode(key));
    final board = File(
      p.join(
        shared.path,
        'envelope_cache',
        'account-$accountHash',
        '$keyHash.json',
      ),
    )..createSync(recursive: true);
    board.writeAsStringSync('{"item":{"id":"1","name":"stale"}}');
    final fallbackBoard = File(
      p.join(
        fallback.path,
        'envelope_cache',
        'account-$accountHash',
        '$keyHash.json',
      ),
    )..createSync(recursive: true);
    fallbackBoard.writeAsStringSync(jsonEncode(env('fallback').raw));
    final pending = Link(
      p.join(
        shared.path,
        'envelope_cache_delete_intents',
        'account-$accountHash',
      ),
    );
    Directory(p.dirname(pending.path)).createSync(recursive: true);
    pending.createSync(sharedRoot.path);
    final realFallback = cacheFallbackDirectory;
    final realOwnership = cacheOwnershipProcess;
    final realSharedRoots = cacheSharedTemporaryRoots;
    addTearDown(() {
      cacheFallbackDirectory = realFallback;
      cacheOwnershipProcess = realOwnership;
      cacheSharedTemporaryRoots = realSharedRoots;
    });
    cacheSharedTemporaryRoots = () => [sharedRoot.path];
    cacheFallbackDirectory = (appName) async => fallback;
    final uid = (await Process.run('id', ['-u'])).stdout as String;
    var ownershipCalls = 0;
    cacheOwnershipProcess = (executable, arguments) async {
      ownershipCalls++;
      if (executable == 'id') return ProcessResult(0, 0, uid, '');
      if (executable == 'stat') {
        final firstPathArgument = cachePlatformName() == 'macos' ? 2 : 3;
        final paths = arguments.skip(firstPathArgument);
          return ProcessResult(
            0,
            0,
            paths.map((_) => uid.trim()).join('\n'),
            '',
          );
      }
      return realOwnership(executable, arguments);
    };
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      return call.method == 'getApplicationSupportDirectory'
          ? shared.path
          : null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final lifecycle = AccountCacheLifecycle();
    final firstRead = EnvelopeCache(lifecycle: lifecycle);
    expect(await firstRead.get(key), isNull);
    expect(board.existsSync(), isTrue);
    expect(pending.existsSync(), isTrue);
    expect(fallbackBoard.existsSync(), isTrue);
    expect(jsonDecode(fallbackBoard.readAsStringSync()), env('fallback').raw);

    final callsAfterFailure = ownershipCalls;
    expect(await firstRead.get(key), isNull);
    expect(ownershipCalls, greaterThan(callsAfterFailure));
    expect(board.existsSync(), isTrue);
    expect(pending.existsSync(), isTrue);
    expect(fallbackBoard.existsSync(), isTrue);

    await firstRead.purgeAccount(account);

    expect(
        Directory(
          p.join(shared.path, 'envelope_cache', 'account-$accountHash'),
        ).existsSync(),
      isFalse,
    );
    expect(
      Directory(
        p.join(fallback.path, 'envelope_cache', 'account-$accountHash'),
      ).existsSync(),
      isFalse,
    );
    expect(
      Directory(
        p.join(
          shared.path,
          'envelope_cache_delete_intents',
          'account-$accountHash',
        ),
      ).existsSync(),
      isFalse,
    );
    expect(sharedRoot.existsSync(), isTrue);

    lifecycle.completeRemoval(account);
    lifecycle.reopen(account);
    final cold = EnvelopeCache(lifecycle: lifecycle);
    expect(await cold.get(key), isNull);
    },
  );

  test(
    'a warm board read does not re-check the base directory per root',
    () async {
    if (!(Platform.isLinux || Platform.isMacOS)) return;
    await cache.put('k', env('hello'));
    final checked = <String>[];
    final realObserver = permissionCheckObserver;
    addTearDown(() => permissionCheckObserver = realObserver);
    permissionCheckObserver = checked.add;

    expect(await cache.get('k'), isNotNull);

    expect(checked.where((path) => path == dir.path), isEmpty);
    },
  );

  test('a failed base restriction is retried by the next write', () async {
    if (!(Platform.isLinux || Platform.isMacOS)) return;
    await chmod('755', dir.path);
    final realChmod = chmodProcess;
    addTearDown(() => chmodProcess = realChmod);
    chmodProcess = (executable, arguments) async =>
        ProcessResult(0, 1, '', 'chmod: Operation not permitted');
    final failed = await cache.putReplacement('k', env('first'));
    expect(failed, isFalse);

    chmodProcess = realChmod;
    expect(await cache.putReplacement('k', env('second')), isTrue);

    expect(FileStat.statSync(dir.path).mode & 0x1FF, 0x1C0);
  });

  test(
    'a truncated entry logs its parse offset and never its contents',
    () async {
    if (Platform.isWindows) return;
    const title = 'Private card title 7c1e';
    final encoded = base64Url.encode(utf8.encode('k'));
    Directory('${dir.path}/envelope_cache').createSync(recursive: true);
      File(
        '${dir.path}/envelope_cache/$encoded.json',
      ).writeAsStringSync('{"item":{"id":"1","name":"$title"');
    final messages = <String>[];
    final previousDebugPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) messages.add(message);
    };
    addTearDown(() => debugPrint = previousDebugPrint);
    final cold = EnvelopeCache(
      directory: dir,
      lifecycle: AccountCacheLifecycle(),
    );

    expect(await cold.get('k'), isNull);

    expect(messages.join('\n'), isNot(contains(title)));
    expect(messages, contains(contains('not valid JSON: offset ')));
    },
  );

  test(
    'an upgrade moves board data out of shared storage and account removal clears it',
    () async {
    if (!(Platform.isLinux || Platform.isMacOS)) return;
    TestWidgetsFlutterBinding.ensureInitialized();
    const account = 'https://planka.example#upgrade';
    const key = '$account-board-1';
      final sandbox =
          await Directory(
      p.join(Directory.current.path, '.dart_tool', 'cache-tests'),
              )
              .create(recursive: true)
              .then((base) => base.createTemp('envelope_upgrade'));
    addTearDown(() => sandbox.delete(recursive: true));
    // The support directory an earlier build used, under the shared /tmp.
    final shared = Directory('/tmp/envelope-upgrade-$pid')..createSync();
    addTearDown(() {
      if (shared.existsSync()) shared.deleteSync(recursive: true);
    });
    await EnvelopeCache(
      directory: shared,
      lifecycle: AccountCacheLifecycle(),
    ).put(key, env('kept'));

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
    final fallback = Directory(p.join(sandbox.path, 'private'));
    cacheFallbackDirectory = (appName) async => fallback;

    final lifecycle = AccountCacheLifecycle();
    final upgraded = EnvelopeCache(lifecycle: lifecycle);
    final migrated = await upgraded.get(key);
    expect(migrated?.raw['item'], containsPair('name', 'kept'));
      expect(Directory('${shared.path}/envelope_cache').existsSync(), isFalse);

    await upgraded.purgeAccount(account);
    // A removed account stays closed until it is signed in again.
    lifecycle.completeRemoval(account);
    lifecycle.reopen(account);

    expect(await upgraded.get(key), isNull);
    final bucket = Directory(
      p.join(
        fallback.path,
        'envelope_cache',
        'account-${sha256.convert(utf8.encode(account))}',
      ),
    );
    expect(
        !bucket.existsSync() || bucket.listSync().whereType<File>().isEmpty,
      isTrue,
    );
    },
  );
}
