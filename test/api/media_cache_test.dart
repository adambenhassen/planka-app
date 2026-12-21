import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:io' as io;
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:fake_async/fake_async.dart';
import 'package:file/file.dart' as file;
import 'package:file/file.dart' as fs;
import 'package:file/local.dart' as local;
import 'package:file/memory.dart' as file_memory;
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:planka_app/api/envelope.dart';
import 'package:planka_app/api/planka_api.dart';
import 'package:planka_app/cache_lifecycle.dart';
import 'package:planka_app/cache_permissions.dart';
import 'package:planka_app/cache_purge.dart';
import 'package:planka_app/state/envelope_cache.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

AccountCacheLocationProvider _cacheLocationFor(Directory directory) =>
    () async => CacheSupportLocation.forTestOverride(directory);

AccountCacheRepositoryFactory _cacheRepositoryAt(
  Directory directory, {
  file.FileSystem? fileSystem,
}) =>
    (namespace) => JsonCacheInfoRepository.withFile(
      (fileSystem ?? local.LocalFileSystem()).file(
        p.join(directory.path, '$namespace.json'),
      ),
    );

Future<String> _indexCachedImage(
  File index,
  File image,
  String account,
  String imageUrl,
) async {
  final key = plankaImageCacheKey(account, imageUrl);
  final seed = JsonCacheInfoRepository.withFile(index);
  expect(await seed.open(), isTrue);
  final touched = DateTime.now();
  await seed.insert(
    CacheObject(
      imageUrl,
      key: key,
      relativePath: p.basename(image.path),
      validTill: touched.add(const Duration(days: 1)),
      touched: touched,
      length: await image.length(),
    ),
  );
  await seed.close();
  return key;
}

class _ControlledMediaCache implements BaseCacheManager {
  _ControlledMediaCache({
    this.writeGate,
    this.failureMessage,
    this.responseStream,
  });

  final Completer<void>? writeGate;
  final String? failureMessage;
  final Stream<FileResponse>? responseStream;
  final entries = <String, Uint8List>{};
  final memory = file_memory.MemoryFileSystem();
  var writes = 0;
  var emptyCalls = 0;
  var disposeCalls = 0;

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
  }) => responseStream ?? const Stream.empty();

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
  }) async {
    final bytes = entries[key];
    if (bytes == null) return null;
    final result = memory.file('/$key')..writeAsBytesSync(bytes);
    return FileInfo(
      result,
      FileSource.Cache,
      DateTime.now().add(const Duration(days: 1)),
      key,
    );
  }

  @override
  Future<FileInfo?> getFileFromMemory(String key) => getFileFromCache(key);

  @override
  Future<file.File> putFile(
    String url,
    Uint8List fileBytes, {
    String? key,
    String? eTag,
    Duration maxAge = const Duration(days: 30),
    String fileExtension = 'file',
  }) async {
    final gate = writeGate;
    if (gate != null) await gate.future;
    final failure = failureMessage;
    if (failure != null) throw StateError(failure);
    final cacheKey = key ?? url;
    writes++;
    entries[cacheKey] = Uint8List.fromList(fileBytes);
    final result = memory.file('/$cacheKey');
    result.writeAsBytesSync(fileBytes);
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
  }) async {
    final bytes = await source.fold<List<int>>([], (all, chunk) {
      all.addAll(chunk);
      return all;
    });
    return putFile(
      url,
      Uint8List.fromList(bytes),
      key: key,
      eTag: eTag,
      maxAge: maxAge,
      fileExtension: fileExtension,
    );
  }

  @override
  Future<void> removeFile(String key) async => entries.remove(key);

  @override
  Future<void> emptyCache() async {
    emptyCalls++;
    entries.clear();
  }

  @override
  Future<void> dispose() async {
    disposeCalls++;
  }
}

class _GatedMemoryImage extends MemoryImage {
  const _GatedMemoryImage(super.bytes, this.gate);

  final _ImageKeyGate gate;

  @override
  Future<MemoryImage> obtainKey(ImageConfiguration configuration) async {
    if (gate.enabled) {
      if (!gate.started.isCompleted) gate.started.complete();
      await gate.release.future;
    }
    return this;
  }
}

class _ImageKeyGate {
  final started = Completer<void>();
  final release = Completer<void>();
  var enabled = false;
}

class _PendingImageStreamCompleter extends ImageStreamCompleter {}

/// A test root outside the shared temporary directory. Caches refuse a support
/// directory under /tmp, so tests that mock the support directory must not
/// create it there.
Future<Directory> createCacheTestRoot(String prefix) async {
  final base = Directory(
    p.join(Directory.current.path, '.dart_tool', 'cache-tests'),
  );
  await base.create(recursive: true);
  return base.createTemp(prefix);
}

void _useLegacyImageCacheRoots(List<Directory> roots) {
  final realRoots = legacyLinuxImageCacheRoots;
  addTearDown(() => legacyLinuxImageCacheRoots = realRoots);
  legacyLinuxImageCacheRoots = () => roots;
}

// Keep real filesystem futures and event-loop yields, but let tests advance
// the cache manager's cleanup and index save timers explicitly.
Future<T> _withCacheTimers<T>(FakeAsync clock, Future<T> Function() action) =>
    runZoned(
      action,
      zoneSpecification: ZoneSpecification(
        createTimer: (_, parent, zone, duration, callback) {
          if (duration == Duration.zero) {
            return parent.createTimer(zone, duration, callback);
          }
          return clock.run((_) => Timer(duration, zone.bindCallback(callback)));
        },
      ),
    );

void _forceModeAtPermissionCheck(
  bool Function(String path) matches,
  String mode,
) {
  final realObserver = permissionCheckObserver;
  addTearDown(() => permissionCheckObserver = realObserver);
  permissionCheckObserver = (path) {
    realObserver(path);
    if (!matches(path) ||
        FileSystemEntity.typeSync(path, followLinks: false) ==
            FileSystemEntityType.notFound) {
      return;
    }
    Process.runSync('chmod', [mode, path]);
  };
}

/// An image cache whose metadata index and image namespace both live in a
/// fresh platform cache directory. [checks] records permission checks on the
/// index.
Future<
  ({
    AccountImageCacheManager cache,
    String index,
    List<String> checks,
    Directory namespace,
  })
>
_indexReadinessFixture(String account) async {
  TestWidgetsFlutterBinding.ensureInitialized();
  final root = await createCacheTestRoot('media_readiness');
  addTearDown(() => root.delete(recursive: true));
  final support = Directory(p.join(root.path, 'support'))..createSync();
  final cacheDirectory = Platform.isLinux ? support : root;
  final namespace = 'planka-images-${sha256.convert(utf8.encode(account))}';
  final index = p.join(cacheDirectory.path, '$namespace.json');
  final imageNamespace = Directory(p.join(cacheDirectory.path, namespace));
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
  final checks = <String>[];
  final realObserver = permissionCheckObserver;
  addTearDown(() => permissionCheckObserver = realObserver);
  permissionCheckObserver = (path) {
    if (path == index) checks.add(path);
  };
  final cache = AccountImageCacheManager(
    lifecycle: AccountCacheLifecycle(),
    fileService: _RecordingFileService(),
  );
  addTearDown(cache.dispose);
  return (
    cache: cache,
    index: index,
    checks: checks,
    namespace: imageNamespace,
  );
}

/// Fails its first open the way sqflite does: the failed open leaves its own
/// connection pending, so every later open of the same store waits forever.
class _FirstOpenFailsRepository extends JsonCacheInfoRepository {
  _FirstOpenFailsRepository(String path) : super.withFile(File(path));

  var _opens = 0;
  final _stalled = Completer<bool>();

  @override
  Future<bool> open() async {
    _opens++;
    if (_opens == 1) throw StateError('open failed');
    return _stalled.future;
  }
}

/// Reports every open as failed without throwing, the way a store reports a
/// failed open that it could not describe.
class _OpenReturnsFalseRepository extends JsonCacheInfoRepository {
  _OpenReturnsFalseRepository(String path) : super.withFile(File(path));

  @override
  Future<bool> open() async => false;
}

class _ConcurrentOpenRepository extends JsonCacheInfoRepository {
  _ConcurrentOpenRepository(
    String path, {
    required this.failedOpenStarted,
    required this.successfulOpenStarted,
    required this.failedOpen,
    required this.successfulOpen,
  }) : super.withFile(File(path));

  final Completer<void> failedOpenStarted;
  final Completer<void> successfulOpenStarted;
  final Completer<bool> failedOpen;
  final Completer<bool> successfulOpen;
  var opens = 0;

  @override
  Future<bool> open() {
    opens++;
    if (opens == 2) {
      failedOpenStarted.complete();
      return failedOpen.future;
    }
    if (opens == 3) {
      successfulOpenStarted.complete();
      return successfulOpen.future;
    }
    return super.open();
  }
}

class _CloseFailsOnceRepository extends JsonCacheInfoRepository {
  _CloseFailsOnceRepository(this._path) : super.withFile(File(_path));

  final String _path;
  var opens = 0;
  var closes = 0;

  @override
  Future<bool> open() async {
    opens++;
    final opened = await super.open();
    if (opens == 1) await Process.run('chmod', ['644', _path]);
    return opened;
  }

  @override
  Future<bool> close() async {
    closes++;
    if (closes == 1) throw StateError('close failed');
    return super.close();
  }
}

class _RecordingFileService extends FileService {
  String? url;
  Map<String, String>? headers;
  var requests = 0;

  @override
  Future<FileServiceResponse> get(
    String url, {
    Map<String, String>? headers,
  }) async {
    this.url = url;
    this.headers = headers;
    requests++;
    return _TestFileServiceResponse();
  }
}

class _SingleSlotFileService extends FileService {
  _SingleSlotFileService() {
    concurrentFetches = 1;
  }

  final first = _FilePhase();
  final urls = <String>[];

  @override
  Future<FileServiceResponse> get(
    String url, {
    Map<String, String>? headers,
  }) async {
    urls.add(url);
    if (urls.length == 1) await first.pause();
    return _TestFileServiceResponse();
  }
}

class _TogglePathDirectory implements Directory {
  _TogglePathDirectory(this._path, this.shouldFailPath, this.error);

  final String _path;
  final bool Function() shouldFailPath;
  final CachePermissionException error;

  @override
  String get path {
    if (shouldFailPath()) throw error;
    return _path;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Points the path_provider channel at [support] and [temporary] for one test.
void _mockPathProvider(Directory support, Directory temporary) {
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
}

class _TestFileServiceResponse implements FileServiceResponse {
  @override
  Stream<List<int>> get content => Stream.value('media'.codeUnits);

  @override
  int? get contentLength => 5;

  @override
  int get statusCode => 200;

  @override
  DateTime get validTill => DateTime.now().add(const Duration(days: 1));

  @override
  String? get eTag => null;

  @override
  String get fileExtension => 'file';
}

/// Sends a chunk and then fails, like a download cut off mid-transfer. The
/// chunk is larger than the redaction window, which holds back its last
/// 256 bytes, so some bytes reach the file before the failure.
class _InterruptedFileService extends FileService {
  @override
  Future<FileServiceResponse> get(
    String url, {
    Map<String, String>? headers,
  }) async => _InterruptedFileServiceResponse();
}

class _InterruptedFileServiceResponse extends _TestFileServiceResponse {
  @override
  Stream<List<int>> get content async* {
    yield List<int>.filled(1024, 0x61);
    throw SocketException('connection reset');
  }
}

class _StatusFileService extends FileService {
  _StatusFileService(this.statusCode);

  final int statusCode;

  @override
  Future<FileServiceResponse> get(
    String url, {
    Map<String, String>? headers,
  }) async => _StatusFileServiceResponse(statusCode);
}

class _StatusFileServiceResponse implements FileServiceResponse {
  _StatusFileServiceResponse(this.statusCode);

  @override
  final int statusCode;

  @override
  Stream<List<int>> get content =>
      throw StateError('Unexpected response body access');

  @override
  int? get contentLength => 0;

  @override
  DateTime get validTill => DateTime.now();

  @override
  String? get eTag => null;

  @override
  String get fileExtension => 'file';
}

class _DelayedStatusFileService extends FileService {
  _DelayedStatusFileService(this.statusCode);

  final int statusCode;
  String? url;
  Map<String, String>? headers;
  final started = Completer<void>();
  final release = Completer<void>();

  @override
  Future<FileServiceResponse> get(
    String url, {
    Map<String, String>? headers,
  }) async {
    this.url = url;
    this.headers = headers;
    started.complete();
    await release.future;
    return _StatusFileServiceResponse(statusCode);
  }
}

class _DelayedFileService extends FileService {
  final started = Completer<void>();
  final release = Completer<void>();

  @override
  Future<FileServiceResponse> get(
    String url, {
    Map<String, String>? headers,
  }) async {
    started.complete();
    await release.future;
    return _DelayedFileServiceResponse();
  }
}

class _DelayedFileServiceResponse implements FileServiceResponse {
  @override
  Stream<List<int>> get content => Stream.value('late'.codeUnits);

  @override
  int? get contentLength => 4;

  @override
  int get statusCode => 200;

  @override
  DateTime get validTill => DateTime.now().add(const Duration(days: 1));

  @override
  String? get eTag => null;

  @override
  String get fileExtension => 'file';
}

class _RecordingLifecycle extends AccountCacheLifecycle {
  final generationRejected = Completer<void>();

  @override
  AccountCacheLease acquire(String accountId, {int? generation}) {
    try {
      return super.acquire(accountId, generation: generation);
    } catch (error) {
      if (generation != null) generationRejected.complete();
      rethrow;
    }
  }
}

class _FilePhase {
  final started = Completer<void>();
  final release = Completer<void>();

  Future<void> pause() {
    if (!started.isCompleted) started.complete();
    return release.future;
  }
}

class _FilesystemPhases {
  final open = _FilePhase();
  final write = _FilePhase();
  final stream = _FilePhase();
  final flush = _FilePhase();
  final close = _FilePhase();
  final closeFinished = Completer<void>();
  var failDelegateOpen = false;
}

class _PhasedFileSystem extends file.ForwardingFileSystem {
  _PhasedFileSystem(this.phases, {this.failFirstDirectoryCreateAt})
    : super(local.LocalFileSystem());

  final _FilesystemPhases phases;
  final String? failFirstDirectoryCreateAt;
  var armed = false;
  var directoryCreateAttempts = 0;
  var failedFirstDirectoryCreate = false;

  bool isMediaPath(String path) => path.contains('planka-images-');

  fs.File wrapFile(io.File delegate) => _PhasedFile(this, delegate);

  fs.Directory wrapDirectory(io.Directory delegate) =>
      _PhasedDirectory(this, delegate);

  @override
  fs.File file(dynamic path) => wrapFile(io.File(super.file(path).path));

  @override
  fs.Directory directory(dynamic path) =>
      wrapDirectory(io.Directory(super.directory(path).path));
}

class _PhasedDirectory
    extends fs.ForwardingFileSystemEntity<fs.Directory, io.Directory>
    with fs.ForwardingDirectory<fs.Directory> {
  _PhasedDirectory(this._fileSystem, this._delegate);

  final _PhasedFileSystem _fileSystem;
  final io.Directory _delegate;

  @override
  fs.FileSystem get fileSystem => _fileSystem;

  @override
  io.Directory get delegate => _delegate;

  @override
  _PhasedDirectory wrap(io.Directory delegate) =>
      _fileSystem.wrapDirectory(delegate) as _PhasedDirectory;

  @override
  fs.Directory wrapDirectory(io.Directory delegate) =>
      _fileSystem.wrapDirectory(delegate);

  @override
  fs.File wrapFile(io.File delegate) => _fileSystem.wrapFile(delegate);

  @override
  fs.Link wrapLink(io.Link delegate) => _fileSystem.link(delegate.path);

  @override
  Future<fs.Directory> create({bool recursive = false}) async {
    if (path == _fileSystem.failFirstDirectoryCreateAt) {
      _fileSystem.directoryCreateAttempts++;
      if (!_fileSystem.failedFirstDirectoryCreate) {
        _fileSystem.failedFirstDirectoryCreate = true;
        throw FileSystemException('temporary directory create failure', path);
      }
    }
    return super.create(recursive: recursive);
  }

  @override
  fs.Directory childDirectory(String basename) =>
      _fileSystem.directory(p.join(path, basename));

  @override
  fs.File childFile(String basename) =>
      _fileSystem.file(p.join(path, basename));

  @override
  fs.Link childLink(String basename) =>
      _fileSystem.link(p.join(path, basename));
}

class _PhasedFile extends file.ForwardingFileSystemEntity<file.File, io.File>
    with file.ForwardingFile {
  _PhasedFile(this._fileSystem, this._delegate);

  final _PhasedFileSystem _fileSystem;
  final io.File _delegate;

  @override
  file.FileSystem get fileSystem => _fileSystem;

  @override
  io.File get delegate => _delegate;

  @override
  _PhasedFile wrap(io.File delegate) =>
      _fileSystem.wrapFile(delegate) as _PhasedFile;

  @override
  file.File wrapFile(io.File delegate) => _fileSystem.wrapFile(delegate);

  @override
  file.Directory wrapDirectory(io.Directory delegate) =>
      _fileSystem.wrapDirectory(delegate);

  @override
  file.Link wrapLink(io.Link delegate) => _fileSystem.link(delegate.path);

  @override
  Future<file.File> writeAsBytes(
    List<int> bytes, {
    io.FileMode mode = io.FileMode.write,
    bool flush = false,
  }) async {
    if (_fileSystem.armed && _fileSystem.isMediaPath(path)) {
      await _fileSystem.phases.write.pause();
    }
    return wrap(await delegate.writeAsBytes(bytes, mode: mode, flush: flush));
  }

  @override
  io.IOSink openWrite({
    io.FileMode mode = io.FileMode.write,
    Encoding encoding = utf8,
  }) {
    if (_fileSystem.armed &&
        _fileSystem.isMediaPath(path) &&
        _fileSystem.phases.failDelegateOpen) {
      throw FileSystemException('delegate open failed', path);
    }
    final sink = delegate.openWrite(mode: mode, encoding: encoding);
    if (!_fileSystem.armed || !_fileSystem.isMediaPath(path)) return sink;
    return io.IOSink(
      _PhasedSinkConsumer(sink, _fileSystem.phases),
      encoding: encoding,
    );
  }
}

class _PhasedSinkConsumer implements StreamConsumer<List<int>> {
  _PhasedSinkConsumer(this._delegate, this._phases);

  final io.IOSink _delegate;
  final _FilesystemPhases _phases;
  var _opened = false;

  Future<void> _waitForOpen() async {
    if (_opened) return;
    _opened = true;
    await _phases.open.pause();
  }

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await _waitForOpen();
    await _phases.stream.pause();
    await _phases.flush.pause();
    await _delegate.addStream(stream);
  }

  @override
  Future<void> close() async {
    await _waitForOpen();
    await _phases.close.pause();
    try {
      await _delegate.close();
    } finally {
      if (!_phases.closeFinished.isCompleted) {
        _phases.closeFinished.complete();
      }
    }
  }
}

class _RepositoryFailure {
  var failNextUpdate = false;
  Completer<void>? updateGate;
  Completer<void>? updateStarted;
  final updateGates = <String, Completer<void>>{};
  final updateStartedByKey = <String, Completer<void>>{};
  final updateGatesByKey = <String, List<Completer<void>>>{};
  final updateStartedByCall = <String, Map<int, Completer<void>>>{};
  final updateCounts = <String, int>{};
  final failKeys = <String>{};
}

class _FailingCacheInfoRepository extends CacheInfoRepository {
  _FailingCacheInfoRepository(this._delegate, this._failure);

  final CacheInfoRepository _delegate;
  final _RepositoryFailure _failure;

  @override
  Future<bool> exists() => _delegate.exists();

  @override
  Future<bool> open() => _delegate.open();

  @override
  Future<dynamic> updateOrInsert(CacheObject cacheObject) async {
    final call = (_failure.updateCounts[cacheObject.key] ?? 0) + 1;
    _failure.updateCounts[cacheObject.key] = call;
    final queuedGates = _failure.updateGatesByKey[cacheObject.key];
    final gate = queuedGates != null && queuedGates.isNotEmpty
        ? queuedGates.removeAt(0)
        : _failure.updateGates[cacheObject.key] ?? _failure.updateGate;
    if (gate != null) {
      _failure.updateStarted?.complete();
      _failure.updateStartedByKey[cacheObject.key]?.complete();
      _failure.updateStartedByCall[cacheObject.key]?[call]?.complete();
      await gate.future;
    }
    if (_failure.failNextUpdate || _failure.failKeys.remove(cacheObject.key)) {
      _failure.failNextUpdate = false;
      throw StateError('metadata write failed');
    }
    return _delegate.updateOrInsert(cacheObject);
  }

  @override
  Future<CacheObject> insert(
    CacheObject cacheObject, {
    bool setTouchedToNow = true,
  }) => _delegate.insert(cacheObject, setTouchedToNow: setTouchedToNow);

  @override
  Future<CacheObject?> get(String key) => _delegate.get(key);

  @override
  Future<int> delete(int id) => _delegate.delete(id);

  @override
  Future<int> deleteAll(Iterable<int> ids) => _delegate.deleteAll(ids);

  @override
  Future<int> update(CacheObject cacheObject, {bool setTouchedToNow = true}) =>
      _delegate.update(cacheObject, setTouchedToNow: setTouchedToNow);

  @override
  Future<List<CacheObject>> getAllObjects() => _delegate.getAllObjects();

  @override
  Future<List<CacheObject>> getObjectsOverCapacity(int capacity) =>
      _delegate.getObjectsOverCapacity(capacity);

  @override
  Future<List<CacheObject>> getOldObjects(Duration maxAge) =>
      _delegate.getOldObjects(maxAge);

  @override
  Future<bool> close() => _delegate.close();

  @override
  Future<void> deleteDataFile() => _delegate.deleteDataFile();
}

void main() {
  final pathFixtures = Directory(
    p.join(Directory.current.path, '.dart_tool', 'media-cache-paths-$pid'),
  );
  final originalHomeDirectory = homeDirectory;
  final originalXdgDataHomePath = linuxXdgDataHomePath;
  final originalCacheEnvironmentVariable = cacheEnvironmentVariable;
  final originalSharedRoots = cacheSharedTemporaryRoots;
  final originalFallbackDirectory = cacheFallbackDirectory;
  final originalLegacyImageRoots = legacyLinuxImageCacheRoots;
  setUpAll(() {
    pathFixtures.createSync(recursive: true);
    homeDirectory = () => pathFixtures.path;
    linuxXdgDataHomePath = () => p.join(pathFixtures.path, 'xdg-data-home');
    cacheSharedTemporaryRoots = () => [
      '/tmp',
      '/var/tmp',
      p.join(pathFixtures.path, 'shared-root'),
    ];
    cacheFallbackDirectory = (appName) async =>
        Directory(p.join(pathFixtures.path, 'fallback', appName));
    legacyLinuxImageCacheRoots = () => [
      Directory(p.join(pathFixtures.path, 'legacy-image-root')),
    ];
  });
  tearDownAll(() {
    homeDirectory = originalHomeDirectory;
    linuxXdgDataHomePath = originalXdgDataHomePath;
    cacheEnvironmentVariable = originalCacheEnvironmentVariable;
    cacheSharedTemporaryRoots = originalSharedRoots;
    cacheFallbackDirectory = originalFallbackDirectory;
    legacyLinuxImageCacheRoots = originalLegacyImageRoots;
    if (pathFixtures.existsSync()) pathFixtures.deleteSync(recursive: true);
  });

  test('purging an account evicts its tracked decoded image keys', () async {
    final lifecycle = AccountCacheLifecycle();
    final cache = _ControlledMediaCache();
    final evicted = <Object>[];
    final manager = AccountImageCacheManager(
      lifecycle: lifecycle,
      createManager: (_) => cache,
      evictImageKey: (key) async => evicted.add(key),
    );
    const accountId = 'https://media.example#u1';
    final key = Object();

    manager.forAccount(accountId);
    manager.trackImageKey(accountId, key);
    await manager.purgeAccount(accountId);

    expect(evicted, [same(key)]);
  });

  test(
    'leaving an account evicts decoded media without deleting its files',
      () async {
    final lifecycle = AccountCacheLifecycle();
    final cache = _ControlledMediaCache();
    final evicted = <Object>[];
    final manager = AccountImageCacheManager(
      lifecycle: lifecycle,
      createManager: (_) => cache,
      evictImageKey: (key) async => evicted.add(key),
    );
    const accountId = 'https://media.example#switch-user';
    final key = Object();

    manager.forAccount(accountId);
    manager.trackImageKey(accountId, key);
    await manager.evictDecodedAccount(accountId);
    manager.trackImageKey(accountId, Object());
    await pumpEventQueue();

    expect(evicted, hasLength(2));
    expect(() => manager.forAccount(accountId), returnsNormally);
    },
  );

  test(
    'a failed decoded eviction fails closed and remains retryable',
      () async {
    var attempts = 0;
    final lifecycle = AccountCacheLifecycle();
    final cache = _ControlledMediaCache();
    final manager = AccountImageCacheManager(
      lifecycle: lifecycle,
      createManager: (_) => cache,
      evictImageKey: (_) async {
        attempts++;
        if (attempts == 1) throw StateError('decoded secret');
      },
    );
    const accountId = 'https://media.example#retry';
    manager.forAccount(accountId);
    manager.trackImageKey(accountId, Object());

    await expectLater(
      manager.evictDecodedAccount(accountId),
      throwsStateError,
    );
    expect(attempts, 1);

    await manager.evictDecodedAccount(accountId);
    expect(attempts, 2);
    },
  );

  testWidgets(
    'default decoded eviction awaits and clears Flutter image cache',
    (tester) async {
      final imageCache = PaintingBinding.instance.imageCache;
      imageCache.clear();
      imageCache.clearLiveImages();
      addTearDown(() {
        imageCache.clear();
        imageCache.clearLiveImages();
      });
      final gate = _ImageKeyGate();
      addTearDown(() {
        if (!gate.release.isCompleted) gate.release.complete();
      });
      final provider = _GatedMemoryImage(Uint8List(0), gate);
      imageCache.putIfAbsent(provider, _PendingImageStreamCompleter.new);
      expect(imageCache.containsKey(provider), isTrue);

      const accountId = 'https://media.example#flutter-cache';
      final manager = AccountImageCacheManager();
      addTearDown(manager.dispose);
      manager.trackImageKey(accountId, provider);
      gate.enabled = true;
      var completed = false;
      final eviction = manager.evictDecodedAccount(accountId).then((_) {
        completed = true;
      });
      await tester.pump();

      expect(gate.started.isCompleted, isTrue);
      expect(completed, isFalse);
      expect(imageCache.containsKey(provider), isTrue);

      gate.release.complete();
      await eviction;

      expect(completed, isTrue);
      expect(imageCache.containsKey(provider), isFalse);
    },
  );

  test('a failed late decoded eviction remains retryable', () async {
    var attempts = 0;
    var failuresRemaining = 1;
    final lifecycle = AccountCacheLifecycle();
    final cache = _ControlledMediaCache();
    final manager = AccountImageCacheManager(
      lifecycle: lifecycle,
      createManager: (_) => cache,
      evictImageKey: (_) async {
        attempts++;
        if (failuresRemaining > 0) {
          failuresRemaining--;
          throw StateError('decoded secret');
        }
      },
    );
    const accountId = 'https://media.example#late-retry';
    manager.forAccount(accountId);
    await manager.evictDecodedAccount(accountId);
    manager.trackImageKey(accountId, Object());
    await pumpEventQueue();
    expect(attempts, 1);

    await manager.evictDecodedAccount(accountId);
    expect(attempts, 2);
  });

  test(
    'a late key is retained when it fails during an eviction pass',
      () async {
    final firstKey = Object();
    final lateKey = Object();
    final firstStarted = Completer<void>();
    final releaseFirst = Completer<void>();
    var attempts = 0;
    final lifecycle = AccountCacheLifecycle();
    final cache = _ControlledMediaCache();
    final manager = AccountImageCacheManager(
      lifecycle: lifecycle,
      createManager: (_) => cache,
      evictImageKey: (key) async {
        attempts++;
        if (identical(key, firstKey)) {
          firstStarted.complete();
          await releaseFirst.future;
        } else if (identical(key, lateKey)) {
          throw StateError('decoded secret');
        }
      },
    );
    const accountId = 'https://media.example#late-during-pass';
    manager.forAccount(accountId);
    manager.trackImageKey(accountId, firstKey);

    final eviction = manager.evictDecodedAccount(accountId);
    await firstStarted.future;
    manager.trackImageKey(accountId, lateKey);
    await pumpEventQueue();
    releaseFirst.complete();
    await eviction;
    expect(attempts, 2);

    await expectLater(
      manager.evictDecodedAccount(accountId),
      throwsStateError,
    );
    expect(attempts, 3);
    },
  );

  TestWidgetsFlutterBinding.ensureInitialized();
  final productionRoot = Directory.systemTemp.createTempSync(
    'media_production',
  );
  tearDownAll(() => productionRoot.delete(recursive: true));

  const accountA = 'https://planka.example#user';
  const accountB = 'https://planka.example#user2';
  const imageUrl = 'https://planka.example/media/shared.png';

  test(
    'same media URL is stored separately and survives another purge',
    () async {
      final directory = await Directory.systemTemp.createTemp('media_cache');
      addTearDown(() => directory.delete(recursive: true));
      final cache = AccountImageCacheManager(
        cacheLocation: _cacheLocationFor(directory),
        createRepository: _cacheRepositoryAt(directory),
      );
      final managerA = cache.forAccount(accountA);
      final managerB = cache.forAccount(accountB);
      final keyA = plankaImageCacheKey(accountA, imageUrl);
      final keyB = plankaImageCacheKey(accountB, imageUrl);

      expect(managerA, isNot(same(managerB)));
      expect(keyA, isNot(keyB));
      expect(keyA, isNot(contains('access-token')));

      await managerA.putFile(
        imageUrl,
        Uint8List.fromList('A'.codeUnits),
        key: keyA,
      );
      await managerB.putFile(
        imageUrl,
        Uint8List.fromList('B'.codeUnits),
        key: keyB,
      );
      expect(
        await managerA.getFileFromCache(keyA, ignoreMemCache: true),
        isNotNull,
      );
      expect(
        await managerB.getFileFromCache(keyB, ignoreMemCache: true),
        isNotNull,
      );
      await cache.dispose();

      final purge = AccountImageCacheManager(
        cacheLocation: _cacheLocationFor(directory),
        createRepository: _cacheRepositoryAt(directory),
      );
      await purge.purgeAccount(accountA);

      final reconstructed = AccountImageCacheManager(
        cacheLocation: _cacheLocationFor(directory),
        createRepository: _cacheRepositoryAt(directory),
      );
      final reconstructedA = reconstructed.forAccount(accountA);
      final reconstructedB = reconstructed.forAccount(accountB);
      expect(await reconstructedA.getFileFromCache(keyA), isNull);
      expect(
        await (await reconstructedB.getFileFromCache(
          keyB,
        ))!.file.readAsString(),
        'B',
      );

      await reconstructed.dispose();
    },
  );

  test('purge rejects metadata paths outside its account namespace', () async {
    final root = await createCacheTestRoot('media_unsafe_relative_path');
    addTearDown(() => root.delete(recursive: true));
    final namespace = Directory(p.join(root.path, 'media'));
    final index = File(p.join(root.path, 'index.json'));
    final escaped = File(p.join(root.path, 'outside.file'))
      ..writeAsStringSync('keep');
    final seed = JsonCacheInfoRepository.withFile(index);
    expect(await seed.open(), isTrue);
    await seed.insert(
      CacheObject(
        'https://planka.example/media/unsafe.png',
        key: 'unsafe-relative-path',
        relativePath: '../outside.file',
        validTill: DateTime.now().add(const Duration(days: 1)),
        touched: DateTime.now(),
        length: 4,
      ),
    );
    await seed.close();
    final cache = AccountImageCacheManager(
      cacheLocation: _cacheLocationFor(namespace),
      createRepository: (_) => JsonCacheInfoRepository.withFile(index),
      fileService: _RecordingFileService(),
    );
    addTearDown(cache.dispose);

    await expectLater(
      cache.purgeAccount(accountA),
      throwsA(isA<CachePurgeException>()),
    );

    expect(escaped.readAsStringSync(), 'keep');
  });

  void useMacOSIndex() {
    TestWidgetsFlutterBinding.ensureInitialized();
    databaseFactory = databaseFactoryFfi;
    if (Platform.isLinux) {
      final realPlatform = cachePlatformName;
      final realFactory = indexStoreFactory;
      final realOwnership = cacheOwnershipProcess;
      addTearDown(() {
        cachePlatformName = realPlatform;
        indexStoreFactory = realFactory;
        cacheOwnershipProcess = realOwnership;
      });
      cachePlatformName = () => 'macos';
      indexStoreFactory = (path) =>
          CacheObjectProvider(path: p.setExtension(path, '.db'));
      cacheOwnershipProcess = (executable, arguments) => realOwnership(
        executable,
        executable == 'stat'
            ? ['-c', '%u', '--', ...arguments.skip(2)]
            : arguments,
      );
    }
  }

  void simulateForeignOwner(String path) {
    final realOwnership = cacheOwnershipProcess;
    addTearDown(() => cacheOwnershipProcess = realOwnership);
    cacheOwnershipProcess = (executable, arguments) async {
      if (executable == 'stat' && arguments.contains(path)) {
        final uid = await realOwnership('id', ['-u']);
        final other = int.parse(uid.stdout as String) == 0 ? 1 : 0;
        return ProcessResult(0, 0, '$other', '');
      }
      return realOwnership(executable, arguments);
    };
  }

  test('a live macOS fallback purge removes a retained source index', () async {
    if (!Platform.isMacOS && !Platform.isLinux) return;
    useMacOSIndex();
    final root = await createCacheTestRoot('media_live_macos_purge');
    addTearDown(() => root.delete(recursive: true));
    final support = Directory(p.join(root.path, 'support'))..createSync();
    final temporary = Directory(p.join(root.path, 'temporary'))..createSync();
    final fallback = Directory(p.join(root.path, 'fallback'));
    final realFallback = cacheFallbackDirectory;
    final realDelete = legacySharedCacheEntryDelete;
    addTearDown(() {
      cacheFallbackDirectory = realFallback;
      legacySharedCacheEntryDelete = realDelete;
      resetCachePermissionProcessStateForTesting();
    });
    cacheFallbackDirectory = (_) async => fallback;
    _mockPathProvider(support, temporary);
    const url = 'https://planka.example/media/retained.png';
    final key = plankaImageCacheKey(accountA, url);
    final namespace = 'planka-images-${sha256.convert(utf8.encode(accountA))}';
    final source = File(p.join(support.path, '$namespace.db'));
    final copy = File(p.join(fallback.path, '$namespace.db'));
    final seed = AccountImageCacheManager(fileService: _RecordingFileService());
    await seed.forAccount(accountA).getSingleFile(url, key: key);
    await seed.dispose();
    expect(source.existsSync(), isTrue);

    // An existing fallback cache selects the migration path on restart.
    Directory(p.join(fallback.path, 'planka-images-${'b' * 64}'))
        .createSync(recursive: true);
    resetCachePermissionProcessStateForTesting();
    legacySharedCacheEntryDelete = (path) async {
      if (path == source.path) throw FileSystemException('busy', path);
      await realDelete(path);
    };
    final live = AccountImageCacheManager(fileService: _RecordingFileService());
    addTearDown(live.dispose);
    final hit = await live.forAccount(accountA).getFileFromCache(key);
    expect(hit, isNotNull);
    expect(copy.existsSync(), isTrue);
    expect(source.existsSync(), isTrue);

    legacySharedCacheEntryDelete = realDelete;
    await live.purgeAccount(accountA);
    expect(source.existsSync(), isFalse);
    expect(copy.existsSync(), isFalse);
    expect(await hit!.file.exists(), isFalse);
  });

  test('a macOS account purge removes only its SQLite index', () async {
    if (!Platform.isMacOS && !Platform.isLinux) return;
    useMacOSIndex();
    final root = await createCacheTestRoot('media_macos_index_purge');
    addTearDown(() => root.delete(recursive: true));
    final support = Directory(p.join(root.path, 'support'))..createSync();
    _mockPathProvider(support, root);
    const urlA = 'https://planka.example/media/purge-a.png';
    const urlB = 'https://planka.example/media/purge-b.png';
    final namespaceA =
        'planka-images-${sha256.convert(utf8.encode(accountA))}';
    final namespaceB =
        'planka-images-${sha256.convert(utf8.encode(accountB))}';
    final indexA = File(p.join(support.path, '$namespaceA.db'));
    final indexB = File(p.join(support.path, '$namespaceB.db'));
    final cache = AccountImageCacheManager(
      fileService: _RecordingFileService(),
    );
    await cache.forAccount(accountA).getSingleFile(
      urlA,
      key: plankaImageCacheKey(accountA, urlA),
    );
    await cache.forAccount(accountB).getSingleFile(
      urlB,
      key: plankaImageCacheKey(accountB, urlB),
    );
    await cache.dispose();
    expect(indexA.existsSync(), isTrue);
    expect(indexB.existsSync(), isTrue);

    final fallback = Directory(p.join(root.path, 'fallback'))..createSync();
    final realFallback = cacheFallbackDirectory;
    addTearDown(() => cacheFallbackDirectory = realFallback);
    cacheFallbackDirectory = (_) async => fallback;
    final oldA = await indexA.copy(p.join(fallback.path, '$namespaceA.db'));
    final oldB = await indexB.copy(p.join(fallback.path, '$namespaceB.db'));
    List<File> interruptedCopies(String namespace) => [
      for (final root in [support, fallback])
        for (final sidecar in ['', '-journal', '-wal', '-shm'])
          File(p.join(root.path, '$namespace.db$sidecar.123.7.tmp'))
            ..writeAsStringSync('unfinished SQLite copy'),
    ];
    final copiesA = interruptedCopies(namespaceA);
    final copiesB = interruptedCopies(namespaceB);
    resetCachePermissionProcessStateForTesting();

    final lifecycle = AccountCacheLifecycle();
    await EnvelopeCache(lifecycle: lifecycle).purgeAccount(accountA);
    final purge = AccountImageCacheManager(
      lifecycle: lifecycle,
      fileService: _RecordingFileService(),
    );
    await purge.purgeAccount(accountA);
    await purge.dispose();

    expect(indexA.existsSync(), isFalse);
    expect(indexB.existsSync(), isTrue);
    expect(oldA.existsSync(), isFalse);
    expect(oldB.existsSync(), isTrue);
    expect(copiesA.map((file) => file.existsSync()), everyElement(isFalse));
    expect(copiesB.map((file) => file.existsSync()), everyElement(isTrue));
    final repositoryA = CacheObjectProvider(path: indexA.path);
    expect(await repositoryA.open(), isTrue);
    expect(await repositoryA.getAllObjects(), isEmpty);
    await repositoryA.close();
    await File(indexA.path).delete();
    final repositoryB = CacheObjectProvider(path: indexB.path);
    expect(await repositoryB.open(), isTrue);
    final objectsB = await repositoryB.getAllObjects();
    expect(objectsB, hasLength(1));
    expect(objectsB.single.key, plankaImageCacheKey(accountB, urlB));
    await repositoryB.close();
  });

  test(
    'macOS account purge preserves unexpected SQLite sidecar directories',
    () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final realPlatform = cachePlatformName;
      addTearDown(() => cachePlatformName = realPlatform);
      cachePlatformName = () => 'macos';
      databaseFactory = databaseFactoryFfi;
      final root = await createCacheTestRoot('media_macos_sidecar_directory');
      addTearDown(() => root.delete(recursive: true));
      final support = Directory(p.join(root.path, 'support'))..createSync();
      _mockPathProvider(support, root);
      final realOwnershipProcess = cacheOwnershipProcess;
      addTearDown(() => cacheOwnershipProcess = realOwnershipProcess);
      final uidResult = await Process.run('id', ['-u']);
      expect(uidResult.exitCode, 0);
      final uid = uidResult.stdout.toString().trim();
      cacheOwnershipProcess = (executable, arguments) async {
        if (executable == 'id') return ProcessResult(0, 0, '$uid\n', '');
        if (executable == 'stat') {
          return ProcessResult(
            0,
            0,
            '${List.filled(arguments.length - 2, uid).join('\n')}\n',
            '',
          );
        }
        return ProcessResult(1, 0, '', 'unexpected ownership command');
      };
      const account = 'https://planka.example#macos-sidecar-directory';
      const url = 'https://planka.example/media/macos-sidecar.png';
      final namespace =
          'planka-images-${sha256.convert(utf8.encode(account))}';
      final seed = AccountImageCacheManager(
        fileService: _RecordingFileService(),
      );
      await seed
          .forAccount(account)
          .getSingleFile(url, key: plankaImageCacheKey(account, url));
      await seed.dispose();

      final sidecar = Directory(p.join(support.path, '$namespace.db-shm'))
        ..createSync();
      final unrelated = File(p.join(sidecar.path, 'unrelated.txt'))
        ..writeAsStringSync('keep');
      final purge = AccountImageCacheManager(
        fileService: _RecordingFileService(),
      );

      await expectLater(
        purge.purgeAccount(account),
        throwsA(isA<CachePurgeException>()),
      );

      expect(await sidecar.exists(), isTrue);
      expect(await unrelated.readAsString(), 'keep');
      await purge.dispose();
    },
  );

  test(
    'purge closes old media handles and leaves another account unchanged',
    () async {
      const accountA = 'https://planka.example#user';
      const accountB = 'https://planka.example#user2';
      const imageUrl = 'https://planka.example/media/shared.png';
      final lifecycle = AccountCacheLifecycle();
      final gate = Completer<void>();
      final cacheA = _ControlledMediaCache(writeGate: gate);
      final cacheB = _ControlledMediaCache();
      final cache = AccountImageCacheManager(
        lifecycle: lifecycle,
        createManager: (accountId) => accountId == accountA ? cacheA : cacheB,
      );
      final handleA = cache.forAccount(accountA);
      final handleB = cache.forAccount(accountB);
      final keyA = plankaImageCacheKey(accountA, imageUrl);
      final keyB = plankaImageCacheKey(accountB, imageUrl);

      await handleB.putFile(
        imageUrl,
        Uint8List.fromList('B'.codeUnits),
        key: keyB,
      );
      final pending = handleA.putFile(
        imageUrl,
        Uint8List.fromList('A'.codeUnits),
        key: keyA,
      );
      final purge = cache.purgeAccount(accountA);

      expect(
        () => cache.forAccount(accountA),
        throwsA(isA<AccountCacheClosedException>()),
      );
      expect(
        handleA.getFileFromCache(keyA),
        throwsA(isA<AccountCacheClosedException>()),
      );

      gate.complete();
      await expectLater(pending, throwsA(isA<AccountCacheClosedException>()));
      await purge;

      expect(cacheA.entries, isEmpty);
      expect(
        (await handleB.getFileFromCache(keyB))!.file.readAsString(),
        completion('B'),
      );
    },
  );

  test('media failures are redacted at the cache boundary', () async {
    const account = 'https://planka.example#user';
    const token = 'secret-access-token';
    final cache = AccountImageCacheManager(
      createManager: (_) => _ControlledMediaCache(failureMessage: token),
    );
    final handle = cache.forAccount(account);

    Object? error;
    try {
      await handle.putFile(
        'https://planka.example/media/image.png?token=$token',
        Uint8List.fromList('A'.codeUnits),
        key: plankaImageCacheKey(
          account,
          'https://planka.example/media/image.png',
        ),
      );
      fail('expected media cache failure');
    } catch (e) {
      error = e;
    }

    expect('$error', isNot(contains(token)));
  });

  test(
    'token canaries do not enter media cache metadata or payloads',
    () async {
      const account = 'https://planka.example#canary';
      const token = 'media-secret-token-canary';
      const url = 'https://planka.example/media/image.png?token=$token';
      final directory = await Directory.systemTemp.createTemp('media_canary');
      addTearDown(() => directory.delete(recursive: true));
      final cache = AccountImageCacheManager(
        cacheLocation: _cacheLocationFor(directory),
        createRepository: _cacheRepositoryAt(directory),
      );
      final manager = cache.forAccount(account, token: token);
      final key = plankaImageCacheKey(account, url);

      await manager.putFile(
        url,
        Uint8List.fromList(token.codeUnits),
        key: key,
        eTag: token,
        fileExtension: token,
      );
      await manager.getFileFromCache(key, ignoreMemCache: true);

      final encoded = base64Url.encode(utf8.encode(token));
      await for (final entry in directory.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entry is! File) continue;
        final contents = await entry.readAsBytes();
        final text = utf8.decode(contents, allowMalformed: true);
        expect(text, isNot(contains(token)));
        expect(text, isNot(contains(encoded)));
        expect(entry.path, isNot(contains(token)));
        expect(entry.path, isNot(contains(encoded)));
      }
      await cache.dispose();
    },
  );

  test('stream writes redact credentials split across chunks', () async {
    const account = 'https://planka.example#stream-canary';
    const token = 'stream-secret-token-canary';
    final backend = _ControlledMediaCache();
    final cache = AccountImageCacheManager(createManager: (_) => backend);
    final manager = cache.forAccount(account, token: token);
    final split = token.length ~/ 2;

    await manager.putFileStream(
      'https://planka.example/media/stream.png',
      Stream.fromIterable([
        token.substring(0, split).codeUnits,
        token.substring(split).codeUnits,
      ]),
      key: plankaImageCacheKey(
        account,
        'https://planka.example/media/stream.png',
      ),
    );

    expect(backend.entries.values.single, isNot(containsAll(token.codeUnits)));
    expect(utf8.decode(backend.entries.values.single), isNot(contains(token)));
  });

  test(
    'account media requests preserve query while cache storage stays safe',
    () async {
      const account = 'https://planka.example#query-account';
      const token = 'account-query-token-canary';
      final directory = await Directory.systemTemp.createTemp('media_query');
      final service = _RecordingFileService();
      final cache = AccountImageCacheManager(
        cacheLocation: _cacheLocationFor(directory),
        createRepository: _cacheRepositoryAt(directory),
        fileService: service,
      );
      var disposed = false;
      addTearDown(() async {
        if (!disposed) await cache.dispose();
        await directory.delete(recursive: true);
      });
      final url =
          'https://planka.example/attachments/a1.png?token=$token&size=large';
      final handle = cache.forAccount(account, token: token);

      final result = await handle.getSingleFile(
        url,
        headers: {'Cookie': 'accessToken=$token'},
      );

      expect(await result.readAsString(), 'media');
      expect(service.url, url);
      expect(service.headers, {'Cookie': 'accessToken=$token'});

      final legacyUrl =
          'https://planka.example/covers/c1.png?token=$token&variant=legacy';
      // ignore: deprecated_member_use
      final legacyStream = handle.getFile(
        legacyUrl,
        headers: {'Cookie': 'accessToken=$token'},
      );
      await legacyStream.drain<void>();
      expect(service.url, legacyUrl);
      expect(service.headers, {'Cookie': 'accessToken=$token'});
      await cache.dispose();
      disposed = true;
      await for (final entry in directory.list(recursive: true)) {
        if (entry is! File) continue;
        final contents = await entry.readAsString();
        expect(contents, isNot(contains(token)));
        expect(entry.path, isNot(contains(token)));
      }
    },
  );

  test(
    'no-key media identities distinguish sanitized query variants',
    () async {
      const account = 'https://planka.example#query-identity';
      const token = 'query-identity-token-canary';
      const base = 'https://planka.example/media/variant.png';
      final backend = _ControlledMediaCache();
      final cache = AccountImageCacheManager(createManager: (_) => backend);
      addTearDown(cache.dispose);
      final handle = cache.forAccount(account, token: token);

      await handle.putFile(
        '$base?token=$token&size=small',
        Uint8List.fromList('small'.codeUnits),
      );
      await handle.putFile(
        '$base?token=$token&size=large',
        Uint8List.fromList('large'.codeUnits),
      );

      expect(backend.entries, hasLength(2));
      expect(backend.entries.keys, everyElement(isNot(contains(token))));
      expect(
        backend.entries.values.map(utf8.decode),
        containsAll(<String>['small', 'large']),
      );
    },
  );

  test(
    'delayed pre-removal transport cannot write into a reauthenticated generation',
    () async {
      const account = 'https://planka.example#delayed-reauth';
      const imageUrl = 'https://planka.example/media/delayed.png';
      final root = await Directory.systemTemp.createTemp(
        'media_delayed_reauth',
      );
      addTearDown(() => root.delete(recursive: true));
      final metadata = Directory(p.join(root.path, 'metadata'));
      await metadata.create(recursive: true);
      final service = _DelayedFileService();
      final failure = _RepositoryFailure()..updateStarted = Completer<void>();
      CacheInfoRepository createRepository(String namespace) =>
          _FailingCacheInfoRepository(
            JsonCacheInfoRepository.withFile(
              File(p.join(metadata.path, '$namespace.json')),
            ),
            failure,
          );
      final lifecycle = _RecordingLifecycle();
      final cache = AccountImageCacheManager(
        lifecycle: lifecycle,
        cacheLocation: _cacheLocationFor(root),
        createRepository: createRepository,
        fileService: service,
      );
      addTearDown(cache.dispose);
      final key = plankaImageCacheKey(account, imageUrl);
      final handle = cache.forAccount(account);
      final streamDone = Completer<void>();
      final subscription = handle
          .getFileStream(imageUrl, key: key)
          .listen((_) {}, onError: (_) {}, onDone: () => streamDone.complete());
      addTearDown(subscription.cancel);

      await service.started.future;
      // Force only the blocked removal to time out. The retry needs the
      // normal drain window while the released transport finishes its I/O.
      final clock = FakeAsync();
      final firstRemoval = expectLater(
        _withCacheTimers(clock, () => cache.purgeAccount(account)),
        throwsA(isA<CachePurgeException>()),
      );
      clock.elapse(lifecycle.removalTimeout);
      await firstRemoval;
      service.release.complete();
      await streamDone.future.timeout(const Duration(seconds: 10));
      await lifecycle.generationRejected.future;
      await cache.purgeAccount(account);

      lifecycle.completeRemoval(account);
      lifecycle.reopen(account);
      final reauthenticated = cache.forAccount(account);

      final namespace = 'planka-images-${sha256.convert(utf8.encode(account))}';
      final namespaceDirectory = Directory(p.join(root.path, namespace));
      if (await namespaceDirectory.exists()) {
        expect(
          await namespaceDirectory
              .list(recursive: true, followLinks: false)
              .where((entry) => entry is File)
              .toList(),
          isEmpty,
        );
      }

      expect(
        await reauthenticated.getFileFromCache(key, ignoreMemCache: true),
        isNull,
      );
      await cache.dispose();
      final cold = AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(),
        cacheLocation: _cacheLocationFor(root),
        createRepository: createRepository,
      );
      addTearDown(cold.dispose);
      expect(
        await cold
            .forAccount(account)
            .getFileFromCache(key, ignoreMemCache: true),
        isNull,
      );
    },
  );

  test(
    'image cache directories are owner-only and every cached file is 0600',
    () async {
      if (!(Platform.isLinux || Platform.isMacOS)) return;
      final root = await Directory.systemTemp.createTemp('media_modes');
      addTearDown(() => root.delete(recursive: true));
      final metadata = Directory(p.join(root.path, 'metadata'))..createSync();
      final cache = AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(),
        cacheLocation: _cacheLocationFor(root),
        createRepository: (namespace) => JsonCacheInfoRepository.withFile(
          File(p.join(metadata.path, '$namespace.json')),
        ),
        fileService: _RecordingFileService(),
      );
      addTearDown(cache.dispose);
      const account = 'https://planka.example#modes';
      const imageUrl = 'https://planka.example/attachments/1/cover.png';
      final handle = cache.forAccount(account);
      final namespace = Directory(
        p.join(
          root.path,
          'planka-images-${sha256.convert(utf8.encode(account))}',
        ),
      );

      final streamed = await handle.getSingleFile(
        imageUrl,
        key: plankaImageCacheKey(account, imageUrl),
      );
      final bytes = await handle.putFile(
        'https://planka.example/attachments/2/bytes.png',
        Uint8List.fromList([1, 2, 3]),
        key: plankaImageCacheKey(account, 'bytes'),
      );

      expect(FileStat.statSync(namespace.path).mode & 0x1FF, 0x1C0);
      expect(FileStat.statSync(streamed.path).mode & 0x1FF, 0x180);
      expect(FileStat.statSync(bytes.path).mode & 0x1FF, 0x180);
    },
  );

  test(
    'an existing world-readable image cache file is restricted on first use',
    () async {
      if (!(Platform.isLinux || Platform.isMacOS)) return;
      final root = await Directory.systemTemp.createTemp('media_legacy_modes');
      addTearDown(() => root.delete(recursive: true));
      const account = 'https://planka.example#legacy-modes';
      final namespace = Directory(
        p.join(
          root.path,
          'planka-images-${sha256.convert(utf8.encode(account))}',
        ),
      )..createSync(recursive: true);
      final legacy = File(p.join(namespace.path, 'legacy.bin'))
        ..writeAsStringSync('old');
      await Process.run('chmod', ['755', namespace.path]);
      await Process.run('chmod', ['644', legacy.path]);
      final metadata = Directory(p.join(root.path, 'metadata'))..createSync();
      const imageUrl = 'https://planka.example/attachments/3/cover.png';
      final key = await _indexCachedImage(
        File(p.join(metadata.path, '${p.basename(namespace.path)}.json')),
        legacy,
        account,
        imageUrl,
      );
      final cache = AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(),
        cacheLocation: _cacheLocationFor(root),
        createRepository: _cacheRepositoryAt(metadata),
        fileService: _RecordingFileService(),
      );
      addTearDown(cache.dispose);

      final cached = await cache
          .forAccount(account)
          .getSingleFile(imageUrl, key: key);

      expect(cached.path, legacy.path);
      expect(FileStat.statSync(namespace.path).mode & 0x1FF, 0x1C0);
      expect(FileStat.statSync(legacy.path).mode & 0x1FF, 0x180);
    },
  );

  test('100 uncached writes preserve the owner-only cache index', () async {
    if (!Platform.isLinux) return;
    final root = await createCacheTestRoot('media_chmod_batch');
    addTearDown(() => root.delete(recursive: true));
    final support = Directory(p.join(root.path, 'support'))..createSync();
    final temporary = Directory(p.join(root.path, 'temporary'))..createSync();
    _mockPathProvider(support, temporary);
    const account = 'https://planka.example#chmod-batch';
    final namespaceName =
        'planka-images-${sha256.convert(utf8.encode(account))}';
    final indexFile = File(p.join(support.path, '$namespaceName.json'));
    const seededIndexEntries = 1000;
    final seedRepository = ownerOnlyCacheInfoRepositoryForTesting(
      namespaceName,
    );
    expect(await seedRepository.open(), isTrue);
    final touched = DateTime.now();
    for (var index = 0; index < seededIndexEntries; index++) {
      await seedRepository.insert(
        CacheObject(
          'https://planka.example/media/seed-$index.png',
          key: 'seed-$index',
          relativePath: 'seed-$index.file',
          validTill: touched.add(const Duration(days: 1)),
          touched: touched,
          length: 1,
        ),
      );
    }
    await seedRepository.close();
    expect(
      jsonDecode(indexFile.readAsStringSync()),
      hasLength(seededIndexEntries),
    );

    final namespace = Directory(p.join(support.path, namespaceName));
    final cache = AccountImageCacheManager(
      lifecycle: AccountCacheLifecycle(),
      fileService: _RecordingFileService(),
    );
    var disposed = false;
    addTearDown(() async {
      if (!disposed) await cache.dispose();
    });
    final chmodPaths = <String>[];
    var chmodCalls = 0;
    final realChmod = chmodProcess;
    chmodProcess = (executable, arguments) async {
      chmodCalls++;
      chmodPaths.addAll(
        arguments
            .skip(1)
            .where(
          (path) =>
              p.isWithin(namespace.path, path) &&
                  !p.basename(path).startsWith('.cache-permissions-sweep-'),
        ),
      );
      return realChmod(executable, arguments);
    };
    addTearDown(() => chmodProcess = realChmod);
    final handle = cache.forAccount(account);
    final warmupUrl = 'https://planka.example/media/warmup.png';
    final warmupKey = plankaImageCacheKey(account, warmupUrl);
    await handle.putFile(
      warmupUrl,
      Uint8List.fromList([0]),
      key: warmupKey,
      fileExtension: 'png',
    );

    // Keep first-use namespace and index setup outside the measured burst.
    chmodPaths.clear();
    chmodCalls = 0;
    final stopwatch = Stopwatch()..start();

    for (var index = 0; index < 100; index++) {
      final url = 'https://planka.example/media/uncached-$index.png';
      await handle.putFile(
        url,
        Uint8List.fromList([index % 256]),
        key: plankaImageCacheKey(account, url),
        fileExtension: 'png',
      );
    }

    stopwatch.stop();
    await cache.dispose();
    disposed = true;
    expect(chmodCalls, 0);
    expect(chmodPaths, isEmpty);
    final namespaceFiles = await Directory(namespace.path)
        .list(recursive: true)
        .where((entry) => entry is File)
        .cast<File>()
        .toList();
    final imageFiles = namespaceFiles
        .where(
          (file) =>
              !p.basename(file.path).startsWith('.cache-permissions-sweep-'),
        )
        .toList();
    expect(imageFiles, hasLength(101));
    expect(
      namespaceFiles.every(
        (file) => FileStat.statSync(file.path).mode & 0x1FF == 0x180,
      ),
      isTrue,
    );
    final entries = jsonDecode(indexFile.readAsStringSync()) as List<dynamic>;
    expect(entries, hasLength(seededIndexEntries + 101));
    expect(
      entries.map((entry) => (entry as Map<String, dynamic>)['_id']),
      List<int>.generate(seededIndexEntries + 101, (index) => index + 1),
    );
    debugPrint(
      '100 image writes after warmup: ${stopwatch.elapsedMilliseconds} ms; '
      '$chmodCalls chmod subprocess calls',
    );

    final eviction = ownerOnlyCacheInfoRepositoryForTesting(namespaceName);
    expect(await eviction.open(), isTrue);
    final ids = List.generate(seededIndexEntries, (i) => seededIndexEntries - i);
    var saveTimers = 0;
    final removed = await runZoned(
      () => eviction.deleteAll([...ids, ids.first, -1]),
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) {
          saveTimers++;
          return parent.createTimer(zone, duration, callback);
        },
      ),
    );
    expect(removed, seededIndexEntries);
    expect(await eviction.getAllObjects(), hasLength(101));
    await eviction.close();
    expect(saveTimers, 1);
    final remaining = jsonDecode(indexFile.readAsStringSync()) as List<dynamic>;
    expect(
      remaining.map((row) => row['_id']),
      orderedEquals(List.generate(101, (i) => seededIndexEntries + i + 1)),
    );
  });

  test('the default image cache uses application support on Linux', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final realPlatform = cachePlatformName;
    addTearDown(() => cachePlatformName = realPlatform);
    cachePlatformName = () => 'linux';
    final root = await createCacheTestRoot('media_default_location_linux');
    addTearDown(() => root.delete(recursive: true));
    final support = Directory(p.join(root.path, 'support'))..createSync();
    final temporary = Directory(p.join(root.path, 'temporary'))..createSync();
    final metadata = Directory(p.join(root.path, 'metadata'))..createSync();
    _mockPathProvider(support, temporary);
    const account = 'https://planka.example#default-location-linux';
    const imageUrl = 'https://planka.example/media/default-location.png';
    final cache = AccountImageCacheManager(
      createRepository: (namespace) => JsonCacheInfoRepository.withFile(
        File(p.join(metadata.path, '$namespace.json')),
      ),
      fileService: _RecordingFileService(),
    );
    addTearDown(cache.dispose);

    final fetched = await cache
        .forAccount(account)
        .getSingleFile(imageUrl, key: plankaImageCacheKey(account, imageUrl));

    expect(p.isWithin(support.path, fetched.path), isTrue);
    expect(p.isWithin(temporary.path, fetched.path), isFalse);
  });

  test(
    'the default repository keeps a fetched image across a relaunch',
    () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      // The default repository is sqflite on macOS; the host test run has no
      // native sqflite plugin, so it needs the FFI factory first.
      databaseFactory = databaseFactoryFfi;
      final root = await createCacheTestRoot('media_default_restart');
      addTearDown(() => root.delete(recursive: true));
      final support = Directory(p.join(root.path, 'support'))..createSync();
      _mockPathProvider(support, root);
      const account = 'https://planka.example#default-restart';
      const imageUrl = 'https://planka.example/media/default-restart.png';
      final key = plankaImageCacheKey(account, imageUrl);
      final service = _RecordingFileService();

      final first = AccountImageCacheManager(fileService: service);
      final fetched = await first
          .forAccount(account)
          .getSingleFile(imageUrl, key: key);
      expect(await fetched.readAsString(), 'media');
      await first.dispose();

      final relaunched = AccountImageCacheManager(fileService: service);
      addTearDown(relaunched.dispose);
      final restored = await relaunched
          .forAccount(account)
          .getFileFromCache(key, ignoreMemCache: true);
      expect(restored, isNotNull);
      expect(await restored!.file.readAsString(), 'media');
      expect(service.requests, 1);
    },
  );

  test('Linux purge during index creation needs no snapshot write', () async {
    if (!Platform.isLinux) return;
    TestWidgetsFlutterBinding.ensureInitialized();
    final root = await createCacheTestRoot('media_creating_purge');
    addTearDown(() => root.delete(recursive: true));
    final support = Directory(p.join(root.path, 'support'))..createSync();
    const account = 'https://planka.example#creating-index';
    final namespace = 'planka-images-${sha256.convert(utf8.encode(account))}';
    final index = File(p.join(support.path, '$namespace.json'))
      ..writeAsStringSync('[]');
    final started = Completer<void>();
    final release = Completer<void>();
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method != 'getApplicationSupportDirectory') return root.path;
      if (!started.isCompleted) started.complete();
      await release.future;
      return support.path;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final cache = AccountImageCacheManager();
    addTearDown(cache.dispose);
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });
    cache.forAccount(account);
    await started.future.timeout(const Duration(seconds: 5));
    final removal = cache.purgeAccount(account);
    await Future<void>.delayed(Duration.zero);
    final observer = cacheSupportMutationStartObserver;
    addTearDown(() => cacheSupportMutationStartObserver = observer);
    cacheSupportMutationStartObserver = (operation) {
      if (operation == 'image-index-save') {
        throw FileSystemException('No space left on device');
      }
    };
    release.complete();
    await removal;
    expect(index.existsSync(), isFalse);
  });

  test(
    'Linux purge discards a pending index save without rewriting it',
    () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final root = await createCacheTestRoot('media_pending_purge');
      addTearDown(() => root.delete(recursive: true));
      final support = Directory(p.join(root.path, 'support'))..createSync();
      _mockPathProvider(support, root);
      const account = 'https://planka.example#pending-index';
      const url = 'https://planka.example/media/pending.png';
      final namespace = 'planka-images-${sha256.convert(utf8.encode(account))}';
      final index = File(p.join(support.path, '$namespace.json'));
      final cache = AccountImageCacheManager();
      addTearDown(cache.dispose);
      final clock = FakeAsync();
      final image = await _withCacheTimers(
        clock,
        () => cache
            .forAccount(account)
            .putFile(
              url,
              Uint8List.fromList([1, 2, 3]),
              key: plankaImageCacheKey(account, url),
            ),
      );
      final pendingTimers = clock.nonPeriodicTimerCount;
      expect(pendingTimers, greaterThan(0));
      expect(jsonDecode(index.readAsStringSync()), isEmpty);
      final previous = permissionCheckObserver;
      addTearDown(() => permissionCheckObserver = previous);
      final rewrites = <String>[];
      permissionCheckObserver = (path) {
        if (path.startsWith('${index.path}.') && path.endsWith('.tmp')) {
          rewrites.add(path);
        }
      };

      await cache.purgeAccount(account);
      expect(index.existsSync(), isFalse);
      expect(clock.nonPeriodicTimerCount, lessThan(pendingTimers));
      clock.flushTimers();
      await Future<void>.delayed(Duration.zero);
      expect(index.existsSync(), isFalse);
      expect(image.existsSync(), isFalse);
      expect(rewrites, isEmpty);
    },
  );

  test('a refresh during queued Linux eviction survives restart', () async {
    if (!Platform.isLinux) return;
    const account = 'https://planka.example#queued-eviction';
    const url = 'https://planka.example/media/queued.png';
    final fixture = await _indexReadinessFixture(account);
    final index = File(fixture.index);
    final image = File(p.join(fixture.namespace.path, 'queued.file'))
      ..createSync(recursive: true)
      ..writeAsStringSync('old');
    final key = await _indexCachedImage(index, image, account, url);
    final rows = jsonDecode(index.readAsStringSync()) as List<dynamic>;
    rows.single['touched'] = DateTime.now()
        .subtract(const Duration(days: 31))
        .millisecondsSinceEpoch;
    index.writeAsStringSync(jsonEncode(rows));
    final handle = fixture.cache.forAccount(account);
    final clock = FakeAsync();
    await _withCacheTimers(clock, () => handle.getFileFromCache('miss'));

    final release = Completer<void>();
    final barrier = serializeCacheSupportMutation(
      'hold eviction',
      () => release.future,
    );
    final starts = <String>[];
    final observer = cacheSupportMutationStartObserver;
    addTearDown(() => cacheSupportMutationStartObserver = observer);
    cacheSupportMutationStartObserver = starts.add;
    try {
      clock.elapse(const Duration(seconds: 10));
      await Future<void>.delayed(Duration.zero);
      final refreshed = await handle.putFile(
        url,
        Uint8List.fromList('refreshed'.codeUnits),
        key: key,
      );
      expect(refreshed.path, image.path);
    } finally {
      release.complete();
      await barrier;
    }
    await fixture.cache.dispose();
    expect(starts, contains('image-index-evict'));
    final cold = AccountImageCacheManager();
    addTearDown(cold.dispose);
    final hit = await cold.forAccount(account).getFileFromCache(key);
    expect(await hit?.file.readAsString(), 'refreshed');
  });

  for (final overCapacity in [false, true]) {
    final reason = overCapacity ? 'over capacity' : 'stale';
    test(
      'Linux timed cleanup removes $reason files and keeps fresh images',
      () async {
        if (!Platform.isLinux) return;
        TestWidgetsFlutterBinding.ensureInitialized();
        final root = await createCacheTestRoot('media_timed_cleanup');
        addTearDown(() => root.delete(recursive: true));
        final support = Directory(p.join(root.path, 'support'))..createSync();
        _mockPathProvider(support, root);
        const account = 'https://planka.example#timed-cleanup';
        final namespace =
            'planka-images-${sha256.convert(utf8.encode(account))}';
        final directory = Directory(p.join(support.path, namespace))
          ..createSync();
        final index = File(p.join(support.path, '$namespace.json'));
        final now = DateTime.now();
        final count = overCapacity ? 201 : 2;
        final victim = '${p.basename(root.path)}.png';
        final unrelated = File(victim)..createSync(exclusive: true);
        addTearDown(() {
          if (unrelated.existsSync()) unrelated.deleteSync();
        });
        final rows = List.generate(count, (i) {
          final url = 'https://planka.example/media/$i.png';
          final image = File(p.join(directory.path, i == 0 ? victim : '$i.png'))
            ..writeAsStringSync('image $i');
          return CacheObject(
            url,
            id: i + 1,
            key: plankaImageCacheKey(account, url),
            relativePath: p.basename(image.path),
            validTill: now.add(const Duration(days: 1)),
            touched: i == 0
                ? now.subtract(Duration(days: overCapacity ? 1 : 31))
                : now,
          ).toMap(setTouchedToNow: false);
        });
        index.writeAsStringSync(jsonEncode(rows));
        final cache = AccountImageCacheManager();
        addTearDown(cache.dispose);
        final handle = cache.forAccount(account);
        final clock = FakeAsync();
        final fresh = await _withCacheTimers(
          clock,
          () => handle.getFileFromCache(rows.last['key'] as String),
        );
        expect(fresh, isNotNull);
        clock.elapse(const Duration(seconds: 10));
        await Future<void>.delayed(Duration.zero);
        await cache.dispose();

        final remaining = jsonDecode(index.readAsStringSync()) as List<dynamic>;
        expect(
          remaining.map((row) => row['key']),
          rows.skip(1).map((row) => row['key']),
        );
        expect(File(p.join(directory.path, victim)).existsSync(), isFalse);
        expect(unrelated.existsSync(), isTrue);
        expect(await fresh!.file.readAsString(), 'image ${count - 1}');
      },
    );
  }

  test(
    'a retired Linux manager cannot recreate its purged index during cleanup',
    () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final root = await createCacheTestRoot('media_retired_cleanup');
      addTearDown(() => root.delete(recursive: true));
      final support = Directory(p.join(root.path, 'support'))..createSync();
      _mockPathProvider(support, root);
      const account = 'https://planka.example#retired-cleanup';
      const staleUrl = 'https://planka.example/media/stale.png';
      const freshUrl = 'https://planka.example/media/fresh.png';
      final namespace = 'planka-images-${sha256.convert(utf8.encode(account))}';
      final index = File(p.join(support.path, '$namespace.json'));
      final lifecycle = AccountCacheLifecycle();
      final seedCache = AccountImageCacheManager(lifecycle: lifecycle);
      addTearDown(seedCache.dispose);
      final seedHandle = seedCache.forAccount(account);
      final staleKey = plankaImageCacheKey(account, staleUrl);
      final freshKey = plankaImageCacheKey(account, freshUrl);
      await seedHandle.putFile(
        staleUrl,
        Uint8List.fromList('stale'.codeUnits),
        key: staleKey,
        maxAge: const Duration(days: -1),
      );
      await seedHandle.putFile(
        freshUrl,
        Uint8List.fromList('fresh'.codeUnits),
        key: freshKey,
      );

      await seedCache.dispose();
      final objects = (jsonDecode(index.readAsStringSync()) as List<dynamic>)
              .cast<Map<String, dynamic>>();
      expect(objects, hasLength(2));
      final staleObject = objects.singleWhere(
        (object) => object['key'] == staleKey,
      );
      staleObject['touched'] = DateTime.now()
          .subtract(const Duration(days: 31))
          .millisecondsSinceEpoch;
      await index.writeAsString(jsonEncode(objects));

      final cache = AccountImageCacheManager(lifecycle: lifecycle);
      addTearDown(cache.dispose);
      final handle = cache.forAccount(account);
      final clock = FakeAsync();
      expect(
        await _withCacheTimers(
          clock,
          () => handle.getFileFromCache(freshKey, ignoreMemCache: true),
        ),
        isNotNull,
      );

      await cache.purgeAccount(account);
      expect(index.existsSync(), isFalse);

      expect(clock.nonPeriodicTimerCount, greaterThan(0));
      clock.flushTimers();
      await Future<void>.delayed(Duration.zero);
      expect(clock.nonPeriodicTimerCount, 0);
      expect(index.existsSync(), isFalse);
    },
  );

  test(
    'a synchronous write to a cached image is refused on Linux and macOS',
    () async {
      if (!cachePermissionsApply) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      databaseFactory = databaseFactoryFfi;
      final root = await createCacheTestRoot('media_sync_refused');
      addTearDown(() => root.delete(recursive: true));
      final support = Directory(p.join(root.path, 'support'))..createSync();
      _mockPathProvider(support, root);
      const account = 'https://planka.example#sync-refused';
      const imageUrl = 'https://planka.example/media/sync-refused.png';
      final key = plankaImageCacheKey(account, imageUrl);
      final cache = AccountImageCacheManager(
        fileService: _RecordingFileService(),
      );
      addTearDown(cache.dispose);
      final handle = cache.forAccount(account);
      await handle.putFile(
        imageUrl,
        Uint8List.fromList('A'.codeUnits),
        key: key,
      );
      final cached = (await handle.getFileFromCache(
        key,
        ignoreMemCache: true,
      ))!.file;

      expect(
        () => cached.writeAsStringSync('late'),
        throwsA(isA<CachePermissionException>()),
      );
      expect(
        () => cached.writeAsBytesSync('late'.codeUnits),
        throwsA(isA<CachePermissionException>()),
      );
      expect(await cached.readAsString(), 'A');
    },
  );

  test('a synchronous write cannot create a cache file on Linux', () async {
    if (!Platform.isLinux) return;
    final root = await createCacheTestRoot('media_sync_no_create');
    addTearDown(() => root.delete(recursive: true));
    const account = 'https://planka.example#sync-no-create';
    const imageUrl = 'https://planka.example/media/sync-no-create.png';
    final key = plankaImageCacheKey(account, imageUrl);
    final cache = AccountImageCacheManager(
      cacheLocation: _cacheLocationFor(root),
      createRepository: _cacheRepositoryAt(root),
      fileService: _RecordingFileService(),
    );
    addTearDown(cache.dispose);
    final handle = cache.forAccount(account);
    await handle.putFile(imageUrl, Uint8List.fromList('A'.codeUnits), key: key);
    final cached = (await handle.getFileFromCache(
      key,
      ignoreMemCache: true,
    ))!.file;
    final path = cached.path;
    await cached.delete();

    expect(
      () => cached.writeAsBytesSync('late'.codeUnits),
      throwsA(isA<CachePermissionException>()),
    );
    expect(File(path).existsSync(), isFalse);
  });

  test(
    'removal during owner-only setup keeps a later stream from writing',
    () async {
      if (!cachePermissionsApply) return;
      final root = await Directory.systemTemp.createTemp('media_sink_removal');
      addTearDown(() => root.delete(recursive: true));
      final cache = AccountImageCacheManager(
        cacheLocation: _cacheLocationFor(root),
        createRepository: _cacheRepositoryAt(root),
        lifecycle: AccountCacheLifecycle(
          removalTimeout: const Duration(seconds: 1),
        ),
      );
      addTearDown(cache.dispose);
      const account = 'https://planka.example#sink-removal';
      const imageUrl = 'https://planka.example/media/sink-removal.png';
      final key = plankaImageCacheKey(account, imageUrl);
      final handle = cache.forAccount(account);
      await handle.putFile(
        imageUrl,
        Uint8List.fromList('A'.codeUnits),
        key: key,
      );
      final file = (await handle.getFileFromCache(
        key,
        ignoreMemCache: true,
      ))!.file;
      final path = file.path;
      file.deleteSync();

      // The first permission check of the setup happens once the temporary
      // sibling exists and before the file is published, so removal is
      // requested while the owner-only setup is still running.
      final started = Completer<void>();
      final realObserver = permissionCheckObserver;
      addTearDown(() => permissionCheckObserver = realObserver);
      permissionCheckObserver = (_) {
        if (!started.isCompleted) started.complete();
      };
      final sink = file.openWrite();
      await started.future;

      await cache.purgeAccount(account);
      await expectLater(
        sink.addStream(Stream.value('late'.codeUnits)),
        throwsA(isA<AccountCacheClosedException>()),
      );
      expect(File(path).existsSync(), isFalse);
    },
  );

  test('the default image cache uses temporary storage on Android', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final realPlatform = cachePlatformName;
    addTearDown(() => cachePlatformName = realPlatform);
    cachePlatformName = () => 'android';
    final root = await createCacheTestRoot('media_default_location_android');
    addTearDown(() => root.delete(recursive: true));
    final support = Directory(p.join(root.path, 'support'))..createSync();
    final temporary = Directory(p.join(root.path, 'temporary'))..createSync();
    final metadata = Directory(p.join(root.path, 'metadata'))..createSync();
    _mockPathProvider(support, temporary);
    const account = 'https://planka.example#default-location-android';
    const imageUrl = 'https://planka.example/media/default-location.png';
    final cache = AccountImageCacheManager(
      createRepository: (namespace) => JsonCacheInfoRepository.withFile(
        File(p.join(metadata.path, '$namespace.json')),
      ),
      fileService: _RecordingFileService(),
    );
    addTearDown(cache.dispose);

    final fetched = await cache
        .forAccount(account)
        .getSingleFile(imageUrl, key: plankaImageCacheKey(account, imageUrl));

    expect(p.isWithin(temporary.path, fetched.path), isTrue);
    expect(p.isWithin(support.path, fetched.path), isFalse);
    expect(cachePermissionsApply, isFalse);
  });

  test('legacy image caches in the temporary directory are deleted', () async {
    if (!(Platform.isLinux || Platform.isMacOS)) return;
    final tmp = await Directory.systemTemp.createTemp('media_legacy_tmp');
    addTearDown(() => tmp.delete(recursive: true));
    final sha = sha256.convert(utf8.encode('https://planka.example#legacy'));
    final legacy = Directory(p.join(tmp.path, 'planka-images-$sha'))
      ..createSync();
    File(p.join(legacy.path, 'image.bin')).writeAsStringSync('cached');
    final unrelated = Directory(p.join(tmp.path, 'unrelated'))..createSync();
    final victim = Directory(p.join(tmp.path, 'victim'))..createSync();
    File(p.join(victim.path, 'keep.txt')).writeAsStringSync('keep');
    final link = p.join(tmp.path, 'planka-images-${'0' * 64}');
    Link(link).createSync(victim.path);

    await removeLegacyImageCache(tmp);

    expect(legacy.existsSync(), isFalse);
    expect(unrelated.existsSync(), isTrue);
    expect(
      FileSystemEntity.typeSync(link, followLinks: false),
      FileSystemEntityType.notFound,
    );
    expect(File(p.join(victim.path, 'keep.txt')).existsSync(), isTrue);
  });

  test(
    'a foreign-owned legacy image root is logged and left untouched',
    () async {
      if (!(Platform.isLinux || Platform.isMacOS)) return;
      final tmp = await Directory.systemTemp.createTemp('media_legacy_foreign');
      addTearDown(() => tmp.delete(recursive: true));
      final legacy = Directory(p.join(tmp.path, 'planka-images-${'f' * 64}'))
        ..createSync();
      final nested = Directory(p.join(legacy.path, 'nested'))..createSync();
      final image = File(p.join(nested.path, 'image.bin'))
        ..writeAsStringSync('keep');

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
                .map((path) => p.equals(path, legacy.path) ? foreignUid : uid)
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
        removeLegacyImageCache(tmp),
        throwsA(isA<CachePurgeException>()),
      );

      expect(legacy.existsSync(), isTrue);
      expect(image.readAsStringSync(), 'keep');
      expect(checkedPaths, [tmp.path, legacy.path]);
      expect(messages, contains(startsWith('legacy cache entry not removed')));
    },
  );

  test(
    'the legacy permission walk leaves a marker so later launches skip it',
    () async {
      if (!(Platform.isLinux || Platform.isMacOS)) return;
      final root = await Directory.systemTemp.createTemp('media_walk_marker');
      addTearDown(() => root.delete(recursive: true));
      const account = 'https://planka.example#walk-marker';
      final namespace = Directory(
        p.join(
          root.path,
          'planka-images-${sha256.convert(utf8.encode(account))}',
        ),
      );
      namespace.createSync(recursive: true);
      File(p.join(namespace.path, 'legacy.bin')).writeAsStringSync('old');
      await Process.run('chmod', ['644', p.join(namespace.path, 'legacy.bin')]);
      final metadata = Directory(p.join(root.path, 'metadata'))..createSync();
      final cache = AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(),
        cacheLocation: _cacheLocationFor(root),
        createRepository: (ns) => JsonCacheInfoRepository.withFile(
          File(p.join(metadata.path, '$ns.json')),
        ),
        fileService: _RecordingFileService(),
      );
      addTearDown(cache.dispose);
      const imageUrl = 'https://planka.example/attachments/5/cover.png';

      await restrictCacheTreeOnce(namespace);

      await cache
          .forAccount(account)
          .getSingleFile(imageUrl, key: plankaImageCacheKey(account, imageUrl));

      final marker = File(
        p.join(namespace.path, '.cache-permissions-sweep-v1'),
      );
      expect(marker.existsSync(), isTrue);
      expect(
        FileStat.statSync(p.join(namespace.path, 'legacy.bin')).mode & 0x1FF,
        0x180,
      );
      expect(FileStat.statSync(marker.path).mode & 0x1FF, 0x180);
    },
  );

  test('a namespace with the owner-only marker is not walked again', () async {
      if (!(Platform.isLinux || Platform.isMacOS)) return;
      final root = await Directory.systemTemp.createTemp('media_marker_skip');
      addTearDown(() => root.delete(recursive: true));
      const account = 'https://planka.example#marker-skip';
      final namespace = Directory(
        p.join(
          root.path,
          'planka-images-${sha256.convert(utf8.encode(account))}',
        ),
      )..createSync(recursive: true);
      File(p.join(namespace.path, '.owner-only')).writeAsStringSync('');
      final legacy = File(p.join(namespace.path, 'legacy.bin'))
        ..writeAsStringSync('old');
      await Process.run('chmod', ['644', legacy.path]);
      final metadata = Directory(p.join(root.path, 'metadata'))..createSync();
      final cache = AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(),
        cacheLocation: _cacheLocationFor(root),
        createRepository: (ns) => JsonCacheInfoRepository.withFile(
          File(p.join(metadata.path, '$ns.json')),
        ),
        fileService: _RecordingFileService(),
      );
      addTearDown(cache.dispose);

      await restrictCacheTreeOnce(namespace);

      expect(FileStat.statSync(legacy.path).mode & 0x1FF, 0x1A4); // 0644
  });

  test(
    'purging an account on Linux removes the default support namespace',
    () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final root = await createCacheTestRoot('media_default_purge');
      addTearDown(() => root.delete(recursive: true));
      final support = Directory(p.join(root.path, 'support'))..createSync();
      final temporary = Directory(p.join(root.path, 'tmp'))..createSync();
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
      const account = 'https://planka.example#default-purge';
      const imageUrl = 'https://planka.example/attachments/9/cover.png';
      final namespace = Directory(
        p.join(
          support.path,
          'planka-images-${sha256.convert(utf8.encode(account))}',
        ),
      );
      final cache = AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(),
        fileService: _RecordingFileService(),
      );
      addTearDown(cache.dispose);

      final cached = await cache
          .forAccount(account)
          .getSingleFile(imageUrl, key: plankaImageCacheKey(account, imageUrl));
      expect(cached.existsSync(), isTrue);
      expect(cached.path, startsWith(namespace.path));

      await cache.purgeAccount(account);

      expect(cached.existsSync(), isFalse);
      expect(namespace.existsSync(), isFalse);
      expect(temporary.listSync(recursive: true), isEmpty);
    },
  );

  test(
    'Linux account purge removes only its abandoned index siblings',
    () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final root = await createCacheTestRoot('media_default_purge_temps');
      addTearDown(() => root.delete(recursive: true));
      final support = Directory(p.join(root.path, 'support'))..createSync();
      final temporary = Directory(p.join(root.path, 'temporary'))..createSync();
      final fallback = Directory(p.join(root.path, 'fallback'))..createSync();
      _mockPathProvider(support, temporary);
      final realFallback = cacheFallbackDirectory;
      addTearDown(() => cacheFallbackDirectory = realFallback);
      cacheFallbackDirectory = (_) async => fallback;

      const account = 'https://planka.example#purge-abandoned-index';
      const otherAccount = 'https://planka.example#keep-other-index';
      String namespaceFor(String id) =>
          'planka-images-${sha256.convert(utf8.encode(id))}';
      final abandoned = <File>[];
      final other = <File>[];
      for (final location in [support, fallback]) {
        final abandonedIndex = namespaceFor(account);
        final otherIndex = namespaceFor(otherAccount);
        final abandonedTemp = File(
          p.join(location.path, '$abandonedIndex.json.123456.7.tmp'),
        )..writeAsStringSync('unfinished account metadata');
        final otherTemp = File(
          p.join(location.path, '$otherIndex.json.123456.8.tmp'),
        )..writeAsStringSync('other account metadata');
        final abandonedArchive = File(
          p.join(location.path, '$abandonedIndex.json.corrupt-123455'),
        )..writeAsStringSync('archived account metadata');
        final abandonedArchiveAttempt = File(
          p.join(location.path, '$abandonedIndex.json.corrupt-123456-2'),
        )..writeAsStringSync('archived account metadata');
        final otherArchive = File(
          p.join(location.path, '$otherIndex.json.corrupt-123456'),
        )..writeAsStringSync('other archived account metadata');
        abandoned.addAll([
          abandonedTemp,
          abandonedArchive,
          abandonedArchiveAttempt,
        ]);
        other.addAll([otherTemp, otherArchive]);
      }

      final cache = AccountImageCacheManager(
        fileService: _RecordingFileService(),
      );
      addTearDown(cache.dispose);

      await cache.purgeAccount(account);

      expect(abandoned.map((file) => file.existsSync()), everyElement(isFalse));
      expect(other.map((file) => file.existsSync()), everyElement(isTrue));
    },
  );

  test(
    'Linux account purge rejects directories at index and sidecar paths',
    () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final root = await createCacheTestRoot('media_index_directory_purge');
      addTearDown(() => root.delete(recursive: true));
      final support = Directory(p.join(root.path, 'support'))..createSync();
      final temporary = Directory(p.join(root.path, 'temporary'))..createSync();
      final fallback = Directory(p.join(root.path, 'fallback'));
      _mockPathProvider(support, temporary);
      final realFallback = cacheFallbackDirectory;
      addTearDown(() => cacheFallbackDirectory = realFallback);
      cacheFallbackDirectory = (_) async => fallback;

      final fixtures = <(String, Directory, File)>[];
      for (final (account, suffix) in [
        ('https://planka.example#directory-index', '.json'),
        ('https://planka.example#directory-sidecar', '.json.corrupt-123456'),
      ]) {
        final namespace =
            'planka-images-${sha256.convert(utf8.encode(account))}';
        final target = Directory(p.join(support.path, '$namespace$suffix'))
          ..createSync();
        final unrelated = File(p.join(target.path, 'unrelated.txt'))
          ..writeAsStringSync('keep');
        fixtures.add((account, target, unrelated));
      }

      for (final (account, target, unrelated) in fixtures) {
        final cache = AccountImageCacheManager(
          fileService: _RecordingFileService(),
        );
        await expectLater(
          cache.purgeAccount(account),
          throwsA(isA<CachePurgeException>()),
        );
        expect(await target.exists(), isTrue);
        expect(await unrelated.readAsString(), 'keep');
        await cache.dispose();
      }
    },
  );

  test(
    'private XDG support serves offline caches beside fallback attachments',
    () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final root = await createCacheTestRoot('media_empty_unsafe_fallback');
      addTearDown(() => root.delete(recursive: true));
      final home = Directory(p.join(root.path, 'home'))..createSync();
      final dataHome = Directory(p.join(root.path, 'private-xdg'))
        ..createSync();
      const appName = 'app.planka.planka_app';
      final support = Directory(p.join(dataHome.path, appName));
      final temporary = Directory(p.join(root.path, 'temporary'))..createSync();

      final realPlatform = cachePlatformName;
      final realHome = homeDirectory;
      final realXdg = linuxXdgDataHomePath;
      final realFallback = cacheFallbackDirectory;
      final realNsswitch = cacheNsswitchConfiguration;
      addTearDown(() {
        cachePlatformName = realPlatform;
        homeDirectory = realHome;
        linuxXdgDataHomePath = realXdg;
        cacheFallbackDirectory = realFallback;
        cacheNsswitchConfiguration = realNsswitch;
        resetCachePermissionProcessStateForTesting();
      });
      cachePlatformName = () => 'linux';
      homeDirectory = () => home.path;
      linuxXdgDataHomePath = () => dataHome.path;
      cacheFallbackDirectory = originalFallbackDirectory;
      cacheNsswitchConfiguration = () async =>
          'passwd: files sss\ngroup: files sss\n';
      resetCachePermissionProcessStateForTesting();
      _mockPathProvider(support, temporary);

      const account = 'https://planka.example#empty-unsafe-fallback';
      const boardKey = '$account-projects';
      const imageUrl = 'https://planka.example/media/offline.png';
      final imageKey = plankaImageCacheKey(account, imageUrl);
      final lifecycle = AccountCacheLifecycle();
      await EnvelopeCache(lifecycle: lifecycle).put(
        boardKey,
        Envelope.parse({
          'item': {'id': 'offline-board', 'name': 'offline'},
        }),
      );
      final initialImages = AccountImageCacheManager(
        lifecycle: lifecycle,
        fileService: _RecordingFileService(),
      );
      final cachedImage = await initialImages
          .forAccount(account)
          .getSingleFile(imageUrl, key: imageKey);
      await initialImages.dispose();

      final fallback = await cacheFallbackDirectory(appName);
      await fallback.create(recursive: true);
      final openedAttachments = Directory(
        p.join(fallback.path, 'opened_attachments'),
      )..createSync();
      File(p.join(openedAttachments.path, 'orphaned-attachment.bin'))
          .writeAsStringSync('attachment');
      final chmod = await Process.run('chmod', ['0775', fallback.parent.path]);
      expect(chmod.exitCode, 0, reason: chmod.stderr.toString());
      expect(
        fallback.listSync().map((entry) => p.basename(entry.path)),
        ['opened_attachments'],
      );
      resetCachePermissionProcessStateForTesting();

      final restartedEnvelope = await EnvelopeCache(
        lifecycle: AccountCacheLifecycle(),
      ).get(boardKey);
      final restartedImages = AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(),
        fileService: _RecordingFileService(),
      );
      final offlineImage = await restartedImages
          .forAccount(account)
          .getFileFromCache(imageKey, ignoreMemCache: true);

      expect(restartedEnvelope?.item['name'], 'offline');
      expect(offlineImage, isNotNull);
      expect(await offlineImage!.file.readAsString(), 'media');
      expect(cachedImage.existsSync(), isTrue);
      await restartedImages.dispose();
    },
  );

  group('Linux image migration retry', () {
    const account = 'https://planka.example#retry-index';
    const url = 'https://planka.example/media/retry.png';
    late File source;
    late File target;
    late String key;
    late AccountImageCacheManager images;
    late Future<List<int>> Function(File) readBytes;

    setUp(() async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final root = await createCacheTestRoot('media_retry_index');
      addTearDown(() => root.delete(recursive: true));
      final xdg = Directory(p.join(root.path, 'shared'))..createSync();
      await Process.run('chmod', ['777', xdg.path]);
      final support = Directory(p.join(xdg.path, 'app.planka.planka_app'))
        ..createSync();
      final fallback = Directory(p.join(root.path, 'fallback'));
      final realXdg = linuxXdgDataHomePath;
      final realFallback = cacheFallbackDirectory;
      readBytes = cacheSharedSupportMigrationReadBytes;
      addTearDown(() {
        linuxXdgDataHomePath = realXdg;
        cacheFallbackDirectory = realFallback;
        cacheSharedSupportMigrationReadBytes = readBytes;
        resetCachePermissionProcessStateForTesting();
      });
      linuxXdgDataHomePath = () => xdg.path;
      cacheFallbackDirectory = (_) async => fallback;
      resetCachePermissionProcessStateForTesting();
      _mockPathProvider(support, root);

      final name = 'planka-images-${sha256.convert(utf8.encode(account))}';
      source = File(p.join(support.path, '$name.json'));
      target = File(p.join(fallback.path, '$name.json'));
      final image = File(p.join(support.path, name, 'retry.png'))
        ..createSync(recursive: true)
        ..writeAsStringSync('offline');
      key = await _indexCachedImage(source, image, account, url);
      cacheSharedSupportMigrationReadBytes = (file) async {
        if (file.path == source.path) throw FileSystemException('copy failed');
        return readBytes(file);
      };
      images = AccountImageCacheManager(lifecycle: AccountCacheLifecycle());
      addTearDown(images.dispose);
    });

    test(
      'cold Linux purge leaves both copies of another account board intact',
      () async {
        if (!Platform.isLinux) return;
        const other = 'https://planka.example#other';
        final board = p.join(
          'envelope_cache',
          'account-${sha256.convert(utf8.encode(other))}',
          '${sha256.convert(utf8.encode('$other-projects'))}.json',
        );
        final original = File(p.join(source.parent.path, board))
          ..createSync(recursive: true)
          ..writeAsStringSync('{"item":{"name":"original"}}');
        final fallback = File(p.join(target.parent.path, board))
          ..createSync(recursive: true)
          ..writeAsStringSync('{"item":{"name":"fallback"}}');
        cacheSharedSupportMigrationReadBytes = readBytes;

        await images.purgeAccount(account);

        expect(source.existsSync(), isFalse);
        expect(original.readAsStringSync(), '{"item":{"name":"original"}}');
        expect(fallback.readAsStringSync(), '{"item":{"name":"fallback"}}');
      },
    );

    test('cold purge removes an interrupted archived index copy', () async {
      if (!Platform.isLinux) return;
      final archive = await source.rename('${source.path}.corrupt-123');
      final check = permissionCheckObserver;
      final cleanup = temporaryFileDelete;
      addTearDown(() {
        permissionCheckObserver = check;
        temporaryFileDelete = cleanup;
      });
      final destination = Directory('${target.path}.corrupt-123');
      File? interrupted;
      permissionCheckObserver = (path) {
        if (path.startsWith('${target.path}.') && path.endsWith('.tmp')) {
          // Block the final rename after the temporary file was created.
          destination.createSync();
        }
      };
      temporaryFileDelete = (file) async {
        interrupted = file;
        throw FileSystemException('cleanup interrupted', file.path);
      };
      await prepareCacheSupportDirectory();
      permissionCheckObserver = check;
      temporaryFileDelete = cleanup;
      await destination.delete();
      expect(await interrupted?.readAsBytes(), await archive.readAsBytes());
      final previous = File('${target.path}.corrupt-123.456.7.tmp')
        ..writeAsStringSync('previous interrupted copy');
      resetCachePermissionProcessStateForTesting();
      await images.purgeAccount(account);
      expect(interrupted!.existsSync(), isFalse);
      expect(previous.existsSync(), isFalse);
      expect(archive.existsSync(), isFalse);
      expect(
        p.basename(interrupted!.path),
        matches(
          RegExp(
            '^${RegExp.escape(p.basename(target.path))}'
            r'\.[0-9]+\.[0-9]+\.tmp$',
          ),
        ),
      );
    });

    Future<void> failPngCopy() async {
      cacheSharedSupportMigrationReadBytes = (file) async {
        if (p.basename(file.path) == 'retry.png') {
          throw FileSystemException('PNG copy failed');
        }
        return readBytes(file);
      };
      final live = images.forAccount(account);
      expect(await live.getFileFromCache(key, ignoreMemCache: true), isNull);
      await images.dispose();
      expect(source.existsSync(), isTrue);
      expect(FileStat.statSync(source.path).mode & 0x1FF, 0x180);

      cacheSharedSupportMigrationReadBytes = readBytes;
    }

    test('purges a failed PNG copy after switching XDG roots', () async {
      if (!Platform.isLinux) return;
      await failPngCopy();
      final oldSupport = source.parent;
      final root = target.parent.parent;
      final image = File(
        p.join(
          oldSupport.path,
          p.basenameWithoutExtension(source.path),
          'retry.png',
        ),
      );
      expect(image.existsSync(), isTrue);
      final next = Directory(p.join(root.path, 'new', 'app.planka.planka_app'))
        ..createSync(recursive: true);
      linuxXdgDataHomePath = () => next.parent.path;
      _mockPathProvider(next, root);
      resetCachePermissionProcessStateForTesting();
      final realOwnership = cacheOwnershipProcess;
      simulateForeignOwner(oldSupport.path);
      await expectLater(
        cacheSupportDirectoriesForPurge(),
        throwsA(isA<CachePermissionFailure>()),
      );
      expect(image.existsSync(), isTrue);
      cacheOwnershipProcess = realOwnership;
      resetCachePermissionProcessStateForTesting();
      final purge = AccountImageCacheManager(lifecycle: AccountCacheLifecycle());
      await purge.purgeAccount(account);
      await purge.dispose();
      expect(image.existsSync(), isFalse);
      expect(source.existsSync(), isFalse);
      expect(target.existsSync(), isFalse);

      linuxXdgDataHomePath = () => oldSupport.parent.path;
      _mockPathProvider(oldSupport, root);
      resetCachePermissionProcessStateForTesting();
      final cold = AccountImageCacheManager(lifecycle: AccountCacheLifecycle());
      addTearDown(cold.dispose);
      expect(await cold.forAccount(account).getFileFromCache(key), isNull);
    });

    test('recovers a failed PNG copy after an offline miss and close', () async {
      if (!Platform.isLinux) return;
      await failPngCopy();
      await prepareCacheSupportDirectory();
      expect(source.existsSync(), isFalse);
      final cold = AccountImageCacheManager(lifecycle: AccountCacheLifecycle());
      addTearDown(cold.dispose);
      final offline = await cold
          .forAccount(account)
          .getFileFromCache(key, ignoreMemCache: true);
      expect(await offline?.file.readAsString(), 'offline');
    });

    test('preserves recovered rows across a live index close', () async {
      if (!Platform.isLinux) return;
      final live = images.forAccount(account);
      expect(await live.getFileFromCache(key, ignoreMemCache: true), isNull);
      expect(jsonDecode(target.readAsStringSync()), isEmpty);
      expect(source.existsSync(), isTrue);

      cacheSharedSupportMigrationReadBytes = readBytes;
      await prepareCacheSupportDirectory();
      expect(source.existsSync(), isFalse);
      final recovered = await live.getFileFromCache(key, ignoreMemCache: true);
      await images.dispose();

      final cold = AccountImageCacheManager(lifecycle: AccountCacheLifecycle());
      addTearDown(cold.dispose);
      final offline = await cold
          .forAccount(account)
          .getFileFromCache(key, ignoreMemCache: true);
      expect(await offline?.file.readAsString(), 'offline');
      expect(await recovered?.file.readAsString(), 'offline');
    });

    test('finishes before media purge after a failed open', () async {
      if (!Platform.isLinux) return;
      final realRead = cacheIndexReadBytes;
      addTearDown(() => cacheIndexReadBytes = realRead);
      cacheIndexReadBytes = (_) async => throw FileSystemException('open');
      final live = images.forAccount(account);
      await expectLater(
        live.getFileFromCache(key, ignoreMemCache: true),
        throwsA(isA<CacheOperationException>()),
      );
      cacheIndexReadBytes = realRead;
      await target.delete();
      final opened = Completer<void>();
      final release = Completer<void>();
      final starts = <String>[];
      final observer = cacheSupportMutationStartObserver;
      cacheSupportMutationStartObserver = starts.add;
      addTearDown(() {
        cacheSupportMutationStartObserver = observer;
        if (!release.isCompleted) release.complete();
      });
      cacheSharedSupportMigrationReadBytes = (file) async {
        if (file.path != source.path) return readBytes(file);
        final handle = await file.open();
        try {
          opened.complete();
          await release.future;
          return await handle.read(await handle.length());
        } finally {
          await handle.close();
        }
      };
      final retry = prepareCacheSupportDirectory();
      await opened.future.timeout(const Duration(seconds: 5));
      final removal = images.purgeAccount(account);
      await Future<void>.delayed(Duration.zero);
      expect(starts, ['shared-support-migration']);
      release.complete();
      await retry;
      await removal;
      expect(starts, ['shared-support-migration', 'linux-media-purge']);
      expect(source.existsSync(), isFalse);
      expect(target.existsSync(), isFalse);
    });
  });

  test(
    'Linux migration completion is scoped to the source support directory',
    () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final root = await createCacheTestRoot('media_scoped_migration_marker');
      addTearDown(() => root.delete(recursive: true));
      final home = Directory(p.join(root.path, 'home'))..createSync();
      final dataHome = Directory(p.join(root.path, 'private-xdg'))
        ..createSync();
      final sharedDataHome = Directory(p.join(root.path, 'shared-xdg'))
        ..createSync();
      final support = Directory(p.join(dataHome.path, 'app.planka.planka_app'));
      final temporary = Directory(p.join(root.path, 'temporary'))..createSync();
      final fallback = Directory(p.join(root.path, 'fallback'));

      final realPlatform = cachePlatformName;
      final realHome = homeDirectory;
      final realXdg = linuxXdgDataHomePath;
      final realSharedRoots = cacheSharedTemporaryRoots;
      final realFallback = cacheFallbackDirectory;
      addTearDown(() {
        cachePlatformName = realPlatform;
        homeDirectory = realHome;
        linuxXdgDataHomePath = realXdg;
        cacheSharedTemporaryRoots = realSharedRoots;
        cacheFallbackDirectory = realFallback;
        resetCachePermissionProcessStateForTesting();
      });
      cachePlatformName = () => 'linux';
      homeDirectory = () => home.path;
      linuxXdgDataHomePath = () => dataHome.path;
      cacheSharedTemporaryRoots = () => [
        '/tmp',
        '/var/tmp',
        sharedDataHome.path,
        p.join(pathFixtures.path, 'shared-root'),
      ];
      cacheFallbackDirectory = (_) async => fallback;
      resetCachePermissionProcessStateForTesting();
      _mockPathProvider(support, temporary);

      const account = 'https://planka.example#scoped-migration-marker';
      const boardKey = '$account-projects';
      const imageUrl = 'https://planka.example/media/scoped-marker.png';
      final imageKey = plankaImageCacheKey(account, imageUrl);
      final lifecycle = AccountCacheLifecycle();
      await EnvelopeCache(lifecycle: lifecycle).put(
        boardKey,
        Envelope.parse({
          'item': {'id': 'offline-board', 'name': 'original xdg'},
        }),
      );
      final initialImages = AccountImageCacheManager(
        lifecycle: lifecycle,
        fileService: _RecordingFileService(),
      );
      await initialImages
          .forAccount(account)
          .getSingleFile(imageUrl, key: imageKey);
      const malformedImageUrl =
          'https://planka.example/media/scoped-marker-malformed.png';
      final malformedImageKey = plankaImageCacheKey(
        account,
        malformedImageUrl,
      );
      await initialImages
          .forAccount(account)
          .getSingleFile(malformedImageUrl, key: malformedImageKey);
      await initialImages.dispose();

      final sourceIndex = File(
        p.join(
          support.path,
          'planka-images-${sha256.convert(utf8.encode(account))}.json',
        ),
      );
      final sourceEntries = jsonDecode(sourceIndex.readAsStringSync())
          as List<dynamic>;
      final malformedEntry = sourceEntries
          .cast<Map<String, dynamic>>()
          .singleWhere((entry) => entry['key'] == malformedImageKey);
      malformedEntry['_id'] = 'malformed';
      sourceIndex.writeAsStringSync(jsonEncode(sourceEntries));

      linuxXdgDataHomePath = () => sharedDataHome.path;
      resetCachePermissionProcessStateForTesting();
      expect((await prepareCacheSupportDirectory()).path, fallback.path);
      expect(
        File(p.join(fallback.path, '.shared-support-migration-complete'))
            .existsSync(),
        isTrue,
      );
      expect(
        Directory(p.join(fallback.path, 'envelope_cache')).existsSync(),
        isFalse,
      );

      final middleImages = AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(),
        fileService: _RecordingFileService(),
      );
      expect(
        await middleImages
            .forAccount(account)
            .getFileFromCache(imageKey, ignoreMemCache: true),
        isNull,
      );
      final fallbackIndex = File(
        p.join(
          fallback.path,
          'planka-images-${sha256.convert(utf8.encode(account))}.json',
        ),
      );
      expect(jsonDecode(fallbackIndex.readAsStringSync()), isEmpty);
      await middleImages.dispose();

      linuxXdgDataHomePath = () => dataHome.path;
      resetCachePermissionProcessStateForTesting();
      final messages = <String>[];
      final realDebugPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) messages.add(message);
      };
      addTearDown(() => debugPrint = realDebugPrint);
      final restartedEnvelope = await EnvelopeCache(
        lifecycle: AccountCacheLifecycle(),
      ).get(boardKey);
      final restartedImages = AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(),
        fileService: _RecordingFileService(),
      );
      final offlineImage = await restartedImages
          .forAccount(account)
          .getFileFromCache(imageKey, ignoreMemCache: true);

      expect(restartedEnvelope?.item['name'], 'original xdg');
      expect(offlineImage, isNotNull);
      expect(await offlineImage!.file.readAsString(), 'media');
      final reconciledIndex = jsonDecode(
        File(
          p.join(
            fallback.path,
            'planka-images-${sha256.convert(utf8.encode(account))}.json',
          ),
        ).readAsStringSync(),
      ) as List<dynamic>;
      expect(reconciledIndex, hasLength(1));
      expect(
        (reconciledIndex.single as Map<String, dynamic>)['key'],
        imageKey,
      );
      expect(
        messages,
        contains(startsWith('cache index entry 1 could not be parsed')),
      );
      await restartedImages.dispose();
    },
  );

  test(
    'Linux account removal purges default support with a private .cache link',
    () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final root = await createCacheTestRoot('media_default_support_purge');
      addTearDown(() => root.delete(recursive: true));
      final home = Directory(p.join(root.path, 'home'))..createSync();
      final cacheTarget = Directory(p.join(root.path, 'cache-target'))
        ..createSync();
      await Process.run('chmod', ['700', cacheTarget.path]);
      Link(p.join(home.path, '.cache')).createSync(cacheTarget.path);
      final dataHome = Directory(
        p.join(home.path, '.local', 'share'),
      )..createSync(recursive: true);
      final support = Directory(
        p.join(dataHome.path, 'app.planka.planka_app'),
      );
      final sharedDataHome = Directory(
        p.join(root.path, 'shared-xdg'),
      )..createSync();
      final temporary = Directory(p.join(root.path, 'temporary'))
        ..createSync();
      final fallback = Directory(p.join(root.path, 'fallback'));

      final realPlatform = cachePlatformName;
      final realHome = homeDirectory;
      final realXdg = linuxXdgDataHomePath;
      final realSharedRoots = cacheSharedTemporaryRoots;
      final realFallback = cacheFallbackDirectory;
      addTearDown(() {
        cachePlatformName = realPlatform;
        homeDirectory = realHome;
        linuxXdgDataHomePath = realXdg;
        cacheSharedTemporaryRoots = realSharedRoots;
        cacheFallbackDirectory = realFallback;
        resetCachePermissionProcessStateForTesting();
      });
      cachePlatformName = () => 'linux';
      homeDirectory = () => home.path;
      linuxXdgDataHomePath = () => dataHome.path;
      cacheSharedTemporaryRoots = () => [
        ...realSharedRoots(),
        sharedDataHome.path,
      ];
      cacheFallbackDirectory = (_) async => fallback;
      resetCachePermissionProcessStateForTesting();
      _mockPathProvider(support, temporary);

      const accountA = 'https://planka.example#default-support-A';
      const accountB = 'https://planka.example#default-support-B';
      const imageUrlA = 'https://planka.example/media/default-A.png';
      const imageUrlB = 'https://planka.example/media/default-B.png';
      const boardKeyA = '$accountA-projects';
      const boardKeyB = '$accountB-projects';
      final imageKeyA = plankaImageCacheKey(accountA, imageUrlA);
      final imageKeyB = plankaImageCacheKey(accountB, imageUrlB);
      final firstLifecycle = AccountCacheLifecycle();
      final firstEnvelopes = EnvelopeCache(lifecycle: firstLifecycle);
      await firstEnvelopes.put(
        boardKeyA,
        Envelope.parse({
          'item': {'id': 'board-A', 'name': 'account A'},
        }),
      );
      await firstEnvelopes.put(
        boardKeyB,
        Envelope.parse({
          'item': {'id': 'board-B', 'name': 'account B'},
        }),
      );
      final firstImages = AccountImageCacheManager(
        lifecycle: firstLifecycle,
        fileService: _RecordingFileService(),
      );
      final cachedImageA = await firstImages
          .forAccount(accountA)
          .getSingleFile(imageUrlA, key: imageKeyA);
      final cachedImageB = await firstImages
          .forAccount(accountB)
          .getSingleFile(imageUrlB, key: imageKeyB);
      await firstImages.dispose();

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

      resetCachePermissionProcessStateForTesting();
      linuxXdgDataHomePath = () => sharedDataHome.path;
      expect((await prepareCacheSupportDirectory()).path, fallback.path);

      final realOwnership = cacheOwnershipProcess;
      addTearDown(() => cacheOwnershipProcess = realOwnership);
      const uid = '12345';
      final ownershipCheckedPaths = <String>{};
      cacheOwnershipProcess = (executable, arguments) async {
        if (executable == 'id') return ProcessResult(0, 0, '$uid\n', '');
        if (executable == 'stat') {
          final paths = arguments.skip(3).toList();
          ownershipCheckedPaths.addAll(paths);
          return ProcessResult(
            0,
            0,
            List.filled(paths.length, uid).join('\n'),
            '',
          );
        }
        return realOwnership(executable, arguments);
      };

      await EnvelopeCache(lifecycle: AccountCacheLifecycle()).purgeAccount(
        accountA,
      );
      final removingImages = AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(),
        fileService: _RecordingFileService(),
      );
      await removingImages.purgeAccount(accountA);
      await removingImages.dispose();

      expect(boardFile(accountA, boardKeyA).existsSync(), isFalse);
      expect(boardFile(accountB, boardKeyB).existsSync(), isTrue);
      expect(cachedImageA.existsSync(), isFalse);
      expect(cachedImageB.existsSync(), isTrue);
      expect(
        ownershipCheckedPaths,
        contains(p.dirname(boardFile(accountA, boardKeyA).path)),
      );
      expect(
        ownershipCheckedPaths,
        contains(
          p.join(
            support.path,
            'planka-images-${sha256.convert(utf8.encode(accountA))}',
          ),
        ),
      );

      resetCachePermissionProcessStateForTesting();
      linuxXdgDataHomePath = () => dataHome.path;
      final restoredEnvelopes = EnvelopeCache(
        lifecycle: AccountCacheLifecycle(),
      );
      expect(await restoredEnvelopes.get(boardKeyA), isNull);
      expect(
        (await restoredEnvelopes.get(boardKeyB))?.item['name'],
        'account B',
      );
      final restoredImages = AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(),
        fileService: _RecordingFileService(),
      );
      expect(
        await restoredImages
            .forAccount(accountA)
            .getFileFromCache(imageKeyA, ignoreMemCache: true),
        isNull,
      );
      final restoredImageB = await restoredImages
          .forAccount(accountB)
          .getFileFromCache(imageKeyB, ignoreMemCache: true);
      expect(restoredImageB, isNotNull);
      expect(await restoredImageB!.file.readAsString(), 'media');
      await restoredImages.dispose();
    },
  );

  test(
    'Linux account removal purges linked custom XDG support after switching roots',
    () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final root = await createCacheTestRoot('media_custom_support_purge');
      addTearDown(() => root.delete(recursive: true));
      final home = Directory(p.join(root.path, 'home'))..createSync();
      final cacheHome = Directory(p.join(home.path, '.cache'))..createSync();
      await Process.run('chmod', ['775', cacheHome.path]);
      final dataHome = Directory(p.join(root.path, 'custom-xdg'))..createSync();
      final replacementDataHome = Directory(
        p.join(root.path, 'replacement-xdg'),
      )..createSync();
      final support = Directory(
        p.join(dataHome.path, 'app.planka.planka_app'),
      );
      final supportTarget = Directory(p.join(root.path, 'support-target'))
        ..createSync();
      await Process.run('chmod', ['700', supportTarget.path]);
      Link(support.path).createSync(supportTarget.path);
      var activeSupport = support;
      final temporary = Directory(p.join(root.path, 'temporary'))..createSync();
      final fallback = Directory(p.join(root.path, 'fallback'));

      final realPlatform = cachePlatformName;
      final realHome = homeDirectory;
      final realXdg = linuxXdgDataHomePath;
      final realFallback = cacheFallbackDirectory;
      final realGroupProcess = cachePrimaryGroupProcess;
      addTearDown(() {
        cachePlatformName = realPlatform;
        homeDirectory = realHome;
        linuxXdgDataHomePath = realXdg;
        cacheFallbackDirectory = realFallback;
        cachePrimaryGroupProcess = realGroupProcess;
        resetCachePermissionProcessStateForTesting();
      });
      cachePlatformName = () => 'linux';
      homeDirectory = () => home.path;
      linuxXdgDataHomePath = () => dataHome.path;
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
          'getApplicationSupportDirectory' => activeSupport.path,
          'getTemporaryDirectory' => temporary.path,
          _ => null,
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      const accountA = 'https://planka.example#custom-support-A';
      const accountB = 'https://planka.example#custom-support-B';
      const imageUrlA = 'https://planka.example/media/custom-A.png';
      const imageUrlB = 'https://planka.example/media/custom-B.png';
      const boardKeyA = '$accountA-projects';
      const boardKeyB = '$accountB-projects';
      final imageKeyA = plankaImageCacheKey(accountA, imageUrlA);
      final imageKeyB = plankaImageCacheKey(accountB, imageUrlB);
      final lifecycle = AccountCacheLifecycle();
      final envelopes = EnvelopeCache(lifecycle: lifecycle);
      await envelopes.put(
        boardKeyA,
        Envelope.parse({
          'item': {'id': 'custom-A', 'name': 'account A'},
        }),
      );
      await envelopes.put(
        boardKeyB,
        Envelope.parse({
          'item': {'id': 'custom-B', 'name': 'account B'},
        }),
      );
      final images = AccountImageCacheManager(
        lifecycle: lifecycle,
        fileService: _RecordingFileService(),
      );
      final cachedImageA = await images
          .forAccount(accountA)
          .getSingleFile(imageUrlA, key: imageKeyA);
      final cachedImageB = await images
          .forAccount(accountB)
          .getSingleFile(imageUrlB, key: imageKeyB);
      await images.dispose();

      File boardFile(String account, String key) => File(
        p.join(
          supportTarget.path,
          'envelope_cache',
          'account-${sha256.convert(utf8.encode(account))}',
          '${sha256.convert(utf8.encode(key))}.json',
        ),
      );
      expect(boardFile(accountA, boardKeyA).existsSync(), isTrue);
      expect(boardFile(accountB, boardKeyB).existsSync(), isTrue);

      linuxXdgDataHomePath = () => replacementDataHome.path;
      activeSupport = Directory(
        p.join(replacementDataHome.path, 'app.planka.planka_app'),
      );
      resetCachePermissionProcessStateForTesting();
      expect((await prepareCacheSupportDirectory()).path, activeSupport.path);

      final realOwnership = cacheOwnershipProcess;
      addTearDown(() => cacheOwnershipProcess = realOwnership);
      const uid = '12345';
      final ownershipCheckedPaths = <String>{};
      cacheOwnershipProcess = (executable, arguments) async {
        if (executable == 'id') return ProcessResult(0, 0, '$uid\n', '');
        if (executable == 'stat') {
          final paths = arguments.skip(3).toList();
          ownershipCheckedPaths.addAll(paths);
          return ProcessResult(
            0,
            0,
            List.filled(paths.length, uid).join('\n'),
            '',
          );
        }
        return realOwnership(executable, arguments);
      };

      await EnvelopeCache(lifecycle: AccountCacheLifecycle()).purgeAccount(
        accountA,
      );
      final removingImages = AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(),
        fileService: _RecordingFileService(),
      );
      await removingImages.purgeAccount(accountA);
      await removingImages.dispose();

      expect(boardFile(accountA, boardKeyA).existsSync(), isFalse);
      expect(boardFile(accountB, boardKeyB).existsSync(), isTrue);
      expect(cachedImageA.existsSync(), isFalse);
      expect(cachedImageB.existsSync(), isTrue);
      expect(
        ownershipCheckedPaths,
        contains(p.dirname(boardFile(accountA, boardKeyA).path)),
      );
      expect(
        ownershipCheckedPaths,
        contains(
          p.join(
            supportTarget.path,
            'planka-images-${sha256.convert(utf8.encode(accountA))}',
          ),
        ),
      );

      resetCachePermissionProcessStateForTesting();
      linuxXdgDataHomePath = () => dataHome.path;
      activeSupport = support;
      final restoredEnvelopes = EnvelopeCache(
        lifecycle: AccountCacheLifecycle(),
      );
      expect(await restoredEnvelopes.get(boardKeyA), isNull);
      expect(
        (await restoredEnvelopes.get(boardKeyB))?.item['name'],
        'account B',
      );
      final restoredImages = AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(),
        fileService: _RecordingFileService(),
      );
      expect(
        await restoredImages
            .forAccount(accountA)
            .getFileFromCache(imageKeyA, ignoreMemCache: true),
        isNull,
      );
      final restoredImageB = await restoredImages
          .forAccount(accountB)
          .getFileFromCache(imageKeyB, ignoreMemCache: true);
      expect(restoredImageB, isNotNull);
      expect(await restoredImageB!.file.readAsString(), 'media');
      await restoredImages.dispose();
    },
  );

  test(
    'Linux account removal reads a legacy support registry after an XDG switch',
    () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final root = await createCacheTestRoot('media_legacy_support_registry');
      addTearDown(() => root.delete(recursive: true));
      final home = Directory(p.join(root.path, 'home'))..createSync();
      final cacheHome = Directory(p.join(home.path, '.cache'))..createSync();
      final firstDataHome = Directory(p.join(root.path, 'first-xdg'))
        ..createSync();
      final secondDataHome = Directory(p.join(root.path, 'second-xdg'))
        ..createSync();
      final support = Directory(
        p.join(firstDataHome.path, 'app.planka.planka_app'),
      );
      var activeSupport = support;
      final temporary = Directory(p.join(root.path, 'temporary'))..createSync();
      final fallback = Directory(p.join(root.path, 'fallback'));

      final realPlatform = cachePlatformName;
      final realHome = homeDirectory;
      final realXdg = linuxXdgDataHomePath;
      final realFallback = cacheFallbackDirectory;
      addTearDown(() {
        cachePlatformName = realPlatform;
        homeDirectory = realHome;
        linuxXdgDataHomePath = realXdg;
        cacheFallbackDirectory = realFallback;
        resetCachePermissionProcessStateForTesting();
      });
      cachePlatformName = () => 'linux';
      homeDirectory = () => home.path;
      linuxXdgDataHomePath = () => firstDataHome.path;
      cacheFallbackDirectory = (_) async => fallback;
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

      const accountA = 'https://planka.example#legacy-support-A';
      const accountB = 'https://planka.example#legacy-support-B';
      const imageUrlA = 'https://planka.example/media/legacy-A.png';
      const imageUrlB = 'https://planka.example/media/legacy-B.png';
      const boardKeyA = '$accountA-projects';
      const boardKeyB = '$accountB-projects';
      final imageKeyA = plankaImageCacheKey(accountA, imageUrlA);
      final imageKeyB = plankaImageCacheKey(accountB, imageUrlB);
      final firstLifecycle = AccountCacheLifecycle();
      final firstEnvelopes = EnvelopeCache(lifecycle: firstLifecycle);
      await firstEnvelopes.put(
        boardKeyA,
        Envelope.parse({
          'item': {'id': 'legacy-A', 'name': 'account A'},
        }),
      );
      await firstEnvelopes.put(
        boardKeyB,
        Envelope.parse({
          'item': {'id': 'legacy-B', 'name': 'account B'},
        }),
      );
      final firstImages = AccountImageCacheManager(
        lifecycle: firstLifecycle,
        fileService: _RecordingFileService(),
      );
      final cachedImageA = await firstImages
          .forAccount(accountA)
          .getSingleFile(imageUrlA, key: imageKeyA);
      final cachedImageB = await firstImages
          .forAccount(accountB)
          .getSingleFile(imageUrlB, key: imageKeyB);
      await firstImages.dispose();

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

      final currentRegistry = Directory(
        p.join(home.path, '.local', 'share', '.planka-cache-support-roots'),
      );
      expect(currentRegistry.existsSync(), isTrue);
      await currentRegistry.delete(recursive: true);
      final legacyRegistry = Directory(
        p.join(cacheHome.path, '.planka-cache-support-roots'),
      )..createSync();
      await Process.run('chmod', ['700', legacyRegistry.path]);
      final recordedSupportPath = p.normalize(support.path);
      final legacyMarker = File(
        p.join(
          legacyRegistry.path,
          'root-${sha256.convert(utf8.encode(recordedSupportPath))}',
        ),
      );
      legacyMarker.writeAsStringSync(recordedSupportPath);
      await Process.run('chmod', ['600', legacyMarker.path]);

      linuxXdgDataHomePath = () => secondDataHome.path;
      activeSupport = Directory(
        p.join(secondDataHome.path, 'app.planka.planka_app'),
      );
      resetCachePermissionProcessStateForTesting();
      expect((await prepareCacheSupportDirectory()).path, activeSupport.path);

      await EnvelopeCache(lifecycle: AccountCacheLifecycle()).purgeAccount(
        accountA,
      );
      final removingImages = AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(),
        fileService: _RecordingFileService(),
      );
      await removingImages.purgeAccount(accountA);
      await removingImages.dispose();

      expect(boardFile(accountA, boardKeyA).existsSync(), isFalse);
      expect(boardFile(accountB, boardKeyB).existsSync(), isTrue);
      expect(cachedImageA.existsSync(), isFalse);
      expect(cachedImageB.existsSync(), isTrue);

      resetCachePermissionProcessStateForTesting();
      linuxXdgDataHomePath = () => firstDataHome.path;
      activeSupport = support;
      final restoredEnvelopes = EnvelopeCache(
        lifecycle: AccountCacheLifecycle(),
      );
      expect(await restoredEnvelopes.get(boardKeyA), isNull);
      expect(
        (await restoredEnvelopes.get(boardKeyB))?.item['name'],
        'account B',
      );
      final restoredImages = AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(),
        fileService: _RecordingFileService(),
      );
      expect(
        await restoredImages
            .forAccount(accountA)
            .getFileFromCache(imageKeyA, ignoreMemCache: true),
        isNull,
      );
      final restoredImageB = await restoredImages
          .forAccount(accountB)
          .getFileFromCache(imageKeyB, ignoreMemCache: true);
      expect(restoredImageB, isNotNull);
      expect(await restoredImageB!.file.readAsString(), 'media');
      await restoredImages.dispose();
    },
  );

  test(
    'Linux account removal reaches private caches under group-writable XDG',
    () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final root = await createCacheTestRoot('media_purge_group_xdg');
      addTearDown(() => root.delete(recursive: true));
      final home = Directory(p.join(root.path, 'home'))..createSync();
      final dataHome = Directory(
        p.join(home.path, '.local', 'share'),
      )..createSync(recursive: true);
      final chmod = await Process.run('chmod', ['0775', dataHome.path]);
      expect(chmod.exitCode, 0, reason: chmod.stderr.toString());
      const appName = 'app.planka.planka_app';
      final support = Directory(p.join(dataHome.path, appName));
      final temporary = Directory(p.join(root.path, 'temporary'))..createSync();
      final fallback = Directory(p.join(root.path, 'fallback'));

      final realPlatform = cachePlatformName;
      final realHome = homeDirectory;
      final realXdg = linuxXdgDataHomePath;
      final realFallback = cacheFallbackDirectory;
      final realGroupProcess = cachePrimaryGroupProcess;
      addTearDown(() {
        cachePlatformName = realPlatform;
        homeDirectory = realHome;
        linuxXdgDataHomePath = realXdg;
        cacheFallbackDirectory = realFallback;
        cachePrimaryGroupProcess = realGroupProcess;
        resetCachePermissionProcessStateForTesting();
      });
      cachePlatformName = () => 'linux';
      homeDirectory = () => home.path;
      linuxXdgDataHomePath = () => dataHome.path;
      cacheFallbackDirectory = (_) async => fallback;
      cachePrimaryGroupProcess = (executable, arguments) async =>
          ProcessResult(
            0,
            0,
            executable == 'id' && arguments.contains('-gn')
                ? 'primary-group\n'
                : 'other-group\n',
            '',
          );
      resetCachePermissionProcessStateForTesting();
      _mockPathProvider(support, temporary);

      const accountA = 'https://planka.example#group-xdg-A';
      const accountB = 'https://planka.example#group-xdg-B';
      const imageUrlA = 'https://planka.example/media/group-xdg-A.png';
      const imageUrlB = 'https://planka.example/media/group-xdg-B.png';
      const boardKeyA = '$accountA-projects';
      const boardKeyB = '$accountB-projects';
      final imageKeyA = plankaImageCacheKey(accountA, imageUrlA);
      final imageKeyB = plankaImageCacheKey(accountB, imageUrlB);
      final lifecycle = AccountCacheLifecycle();
      final envelopes = EnvelopeCache(lifecycle: lifecycle);
      await envelopes.put(
        boardKeyA,
        Envelope.parse({
          'item': {'id': 'group-A', 'name': 'account A'},
        }),
      );
      await envelopes.put(
        boardKeyB,
        Envelope.parse({
          'item': {'id': 'group-B', 'name': 'account B'},
        }),
      );
      final images = AccountImageCacheManager(
        fileService: _RecordingFileService(),
      );
      final cachedImageA = await images
          .forAccount(accountA)
          .getSingleFile(imageUrlA, key: imageKeyA);
      final cachedImageB = await images
          .forAccount(accountB)
          .getSingleFile(imageUrlB, key: imageKeyB);
      await images.dispose();

      File boardFile(String account, String key) => File(
        p.join(
          fallback.path,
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
        Directory(
          p.join(dataHome.path, '.planka-cache-support-roots'),
        ).existsSync(),
        isFalse,
      );

      resetCachePermissionProcessStateForTesting();
      await EnvelopeCache(lifecycle: AccountCacheLifecycle()).purgeAccount(
        accountA,
      );
      final removingImages = AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(),
        fileService: _RecordingFileService(),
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
        fileService: _RecordingFileService(),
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
      expect(await restoredB!.file.readAsString(), 'media');
      await coldImages.dispose();
    },
  );

  test(
    'Linux cold reads and removal work with USERPROFILE and custom XDG',
    () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final root = await createCacheTestRoot('media_userprofile_xdg');
      addTearDown(() => root.delete(recursive: true));
      final userProfile = Directory(p.join(root.path, 'user-profile'))
        ..createSync();
      final dataHome = Directory(p.join(root.path, 'custom-xdg'))
        ..createSync();
      const appName = 'app.planka.planka_app';
      final support = Directory(p.join(dataHome.path, appName));
      final temporary = Directory(p.join(root.path, 'temporary'))..createSync();
      final environment = <String, String>{
        'USERPROFILE': userProfile.path,
        'XDG_DATA_HOME': dataHome.path,
      };

      final realPlatform = cachePlatformName;
      final realEnvironment = cacheEnvironmentVariable;
      final realHome = homeDirectory;
      final realXdg = linuxXdgDataHomePath;
      final realFallback = cacheFallbackDirectory;
      addTearDown(() {
        cachePlatformName = realPlatform;
        cacheEnvironmentVariable = realEnvironment;
        homeDirectory = realHome;
        linuxXdgDataHomePath = realXdg;
        cacheFallbackDirectory = realFallback;
        resetCachePermissionProcessStateForTesting();
      });
      cachePlatformName = () => 'linux';
      cacheEnvironmentVariable = (name) => environment[name];
      homeDirectory = originalHomeDirectory;
      linuxXdgDataHomePath = originalXdgDataHomePath;
      cacheFallbackDirectory = originalFallbackDirectory;
      expect(cacheEnvironmentVariable('HOME'), isNull);
      expect(cacheEnvironmentVariable('USERPROFILE'), userProfile.path);
      expect(cacheEnvironmentVariable('XDG_DATA_HOME'), dataHome.path);
      resetCachePermissionProcessStateForTesting();
      _mockPathProvider(support, temporary);

      const accountA = 'https://planka.example#userprofile-xdg-A';
      const accountB = 'https://planka.example#userprofile-xdg-B';
      const imageUrlA = 'https://planka.example/media/userprofile-A.png';
      const imageUrlB = 'https://planka.example/media/userprofile-B.png';
      const boardKeyA = '$accountA-projects';
      const boardKeyB = '$accountB-projects';
      final imageKeyA = plankaImageCacheKey(accountA, imageUrlA);
      final imageKeyB = plankaImageCacheKey(accountB, imageUrlB);
      final lifecycle = AccountCacheLifecycle();
      final envelopes = EnvelopeCache(lifecycle: lifecycle);
      await envelopes.put(
        boardKeyA,
        Envelope.parse({
          'item': {'id': 'profile-A', 'name': 'account A'},
        }),
      );
      await envelopes.put(
        boardKeyB,
        Envelope.parse({
          'item': {'id': 'profile-B', 'name': 'account B'},
        }),
      );
      final images = AccountImageCacheManager(
        lifecycle: lifecycle,
        fileService: _RecordingFileService(),
      );
      final imageA = await images
          .forAccount(accountA)
          .getSingleFile(imageUrlA, key: imageKeyA);
      final imageB = await images
          .forAccount(accountB)
          .getSingleFile(imageUrlB, key: imageKeyB);
      await images.dispose();

      final registry = Directory(
        p.join(
          userProfile.path,
          '.local',
          'share',
          '.planka-cache-support-roots',
        ),
      );
      expect(registry.existsSync(), isTrue);
      expect(FileStat.statSync(registry.path).mode & 0x1FF, 0x1C0);

      resetCachePermissionProcessStateForTesting();
      final coldBoards = EnvelopeCache(lifecycle: AccountCacheLifecycle());
      expect((await coldBoards.get(boardKeyA))?.item['name'], 'account A');
      expect((await coldBoards.get(boardKeyB))?.item['name'], 'account B');
      final coldImages = AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(),
        fileService: _RecordingFileService(),
      );
      final coldImageA = await coldImages
          .forAccount(accountA)
          .getFileFromCache(imageKeyA, ignoreMemCache: true);
      final coldImageB = await coldImages
          .forAccount(accountB)
          .getFileFromCache(imageKeyB, ignoreMemCache: true);
      expect(coldImageA, isNotNull);
      expect(coldImageB, isNotNull);
      await coldImages.dispose();

      await EnvelopeCache(lifecycle: AccountCacheLifecycle()).purgeAccount(
        accountA,
      );
      final removingImages = AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(),
        fileService: _RecordingFileService(),
      );
      await removingImages.purgeAccount(accountA);
      await removingImages.dispose();

      final restoredBoards = EnvelopeCache(lifecycle: AccountCacheLifecycle());
      expect(await restoredBoards.get(boardKeyA), isNull);
      expect((await restoredBoards.get(boardKeyB))?.item['name'], 'account B');
      final restoredImages = AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(),
        fileService: _RecordingFileService(),
      );
      expect(
        await restoredImages
            .forAccount(accountA)
            .getFileFromCache(imageKeyA, ignoreMemCache: true),
        isNull,
      );
      final restoredB = await restoredImages
          .forAccount(accountB)
          .getFileFromCache(imageKeyB, ignoreMemCache: true);
      expect(restoredB, isNotNull);
      expect(await restoredB!.file.readAsString(), 'media');
      expect(imageA.existsSync(), isFalse);
      expect(imageB.existsSync(), isTrue);
      await restoredImages.dispose();
    },
  );

  for (final platformName in ['linux', 'macos']) {
    test(
      'a cached image read does not resolve its $platformName base again',
      () async {
        TestWidgetsFlutterBinding.ensureInitialized();
        final realPlatform = cachePlatformName;
        addTearDown(() => cachePlatformName = realPlatform);
        cachePlatformName = () => platformName;
        final root = await createCacheTestRoot(
          'media_cached_read_$platformName',
        );
        addTearDown(() => root.delete(recursive: true));
        final support = Directory(p.join(root.path, 'support'))..createSync();
        final temporary = Directory(p.join(root.path, 'tmp'))..createSync();
        var supportResolutions = 0;
        var temporaryResolutions = 0;
        const channel = MethodChannel('plugins.flutter.io/path_provider');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(channel, (call) async {
          switch (call.method) {
            case 'getApplicationSupportDirectory':
              supportResolutions++;
              return support.path;
            case 'getTemporaryDirectory':
              temporaryResolutions++;
              return temporary.path;
            default:
              return null;
          }
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        const account = 'https://planka.example#cached-base-read';
        const imageUrl = 'https://planka.example/media/cached-base-read.png';
        final key = plankaImageCacheKey(account, imageUrl);
        final cache = AccountImageCacheManager(
          lifecycle: AccountCacheLifecycle(),
          fileService: _RecordingFileService(),
        );
        addTearDown(cache.dispose);
        final handle = cache.forAccount(account);

        final written = await handle.getSingleFile(imageUrl, key: key);
        final supportCalls = supportResolutions;
        final temporaryCalls = temporaryResolutions;
        final cached = await handle.getFileFromCache(key, ignoreMemCache: true);

        expect(written.existsSync(), isTrue);
        expect(
          p.isWithin(
            platformName == 'linux' ? support.path : temporary.path,
            written.path,
          ),
          isTrue,
        );
        expect(cached, isNotNull);
        expect(supportResolutions, supportCalls);
        expect(temporaryResolutions, temporaryCalls);
      },
    );
  }

  test(
    'a new image namespace and requested file are owner-only',
    () async {
      if (!cachePermissionsApply) return;
      final root = await Directory.systemTemp.createTemp('media_new_marker');
      addTearDown(() => root.delete(recursive: true));
      const account = 'https://planka.example#new-marker';
      final namespace = Directory(
        p.join(
          root.path,
          'planka-images-${sha256.convert(utf8.encode(account))}',
        ),
      );
      final metadata = Directory(p.join(root.path, 'metadata'))..createSync();
      final cache = AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(),
        cacheLocation: _cacheLocationFor(root),
        createRepository: (ns) => JsonCacheInfoRepository.withFile(
          File(p.join(metadata.path, '$ns.json')),
        ),
        fileService: _RecordingFileService(),
      );
      addTearDown(cache.dispose);
      const imageUrl = 'https://planka.example/attachments/6/cover.png';

      final cached = await cache
          .forAccount(account)
          .getSingleFile(imageUrl, key: plankaImageCacheKey(account, imageUrl));

      expect(FileStat.statSync(namespace.path).mode & 0x1FF, 0x1C0);
      expect(FileStat.statSync(cached.path).mode & 0x1FF, 0x180);
    },
  );

  test(
    'a cached image lookup does not wait for an unrelated namespace sweep',
    () async {
      if (!cachePermissionsApply || !(Platform.isLinux || Platform.isMacOS)) {
        return;
      }
      TestWidgetsFlutterBinding.ensureInitialized();
      const account = 'https://planka.example#nonblocking-namespace-sweep';
      final root = await createCacheTestRoot('media_nonblocking_sweep');
      addTearDown(() => root.delete(recursive: true));
      final namespaceName =
          'planka-images-${sha256.convert(utf8.encode(account))}';
      final namespace = Directory(
        p.join(root.path, namespaceName),
      )..createSync();
      final requested = File(p.join(namespace.path, 'requested.png'))
        ..writeAsStringSync('cached image');
      final unrelated = File(p.join(namespace.path, 'unrelated.png'))
        ..writeAsStringSync('legacy image');
      await Process.run('chmod', ['0755', namespace.path]);
      await Process.run('chmod', ['0644', requested.path]);
      await Process.run('chmod', ['0644', unrelated.path]);

      final index = File(p.join(root.path, '$namespaceName.json'));
      final key = await _indexCachedImage(
        index,
        requested,
        account,
        'https://planka.example/media/requested.png',
      );
      await Process.run('chmod', ['0600', index.path]);

      final sweepStarted = Completer<void>();
      final continueSweep = Completer<void>();
      final realSweepObserver = cacheTreeSweepObserver;
      cacheTreeSweepObserver = (path) async {
        realSweepObserver(path);
        if (p.equals(path, namespace.path)) {
          if (!sweepStarted.isCompleted) sweepStarted.complete();
          await continueSweep.future;
        }
      };
      addTearDown(() {
        cacheTreeSweepObserver = realSweepObserver;
        if (!continueSweep.isCompleted) continueSweep.complete();
        resetCachePermissionProcessStateForTesting();
      });
      resetCachePermissionProcessStateForTesting();
      final sweep = restrictCacheTreeOnce(namespace);
      await sweepStarted.future.timeout(const Duration(seconds: 5));

      final cache = AccountImageCacheManager(
        cacheLocation: _cacheLocationFor(root),
        createRepository: _cacheRepositoryAt(root),
      );
      addTearDown(cache.dispose);
      try {
        final cached = await cache
            .forAccount(account)
            .getFileFromCache(key, ignoreMemCache: true)
            .timeout(const Duration(seconds: 5));

        expect(cached, isNotNull);
        expect(await cached!.file.readAsString(), 'cached image');
        expect(FileStat.statSync(namespace.path).mode & 0x1FF, 0x1C0);
        expect(FileStat.statSync(requested.path).mode & 0x1FF, 0x180);
        expect(FileStat.statSync(unrelated.path).mode & 0x1FF, 0x1A4);
      } finally {
        if (!continueSweep.isCompleted) continueSweep.complete();
        await sweep;
      }
      expect(FileStat.statSync(unrelated.path).mode & 0x1FF, 0x180);
    },
  );

  test(
    'a legacy image cache that cannot be deleted is reported, not swallowed',
    () async {
      final tmp = await Directory.systemTemp.createTemp('media_legacy_locked');
      addTearDown(() => tmp.delete(recursive: true));
      final sha = sha256.convert(utf8.encode('https://planka.example#locked'));
      Directory(p.join(tmp.path, 'planka-images-$sha')).createSync();
      final realDelete = legacyEntryDelete;
      addTearDown(() => legacyEntryDelete = realDelete);
      legacyEntryDelete = (entry) async {
        throw FileSystemException('delete denied', entry.path);
      };

      await expectLater(
        removeLegacyImageCache(tmp),
        throwsA(isA<CachePurgeException>()),
      );
    },
  );

  test(
    'the startup legacy purge completes without throwing when a delete fails',
    () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final tmp = await Directory.systemTemp.createTemp('media_legacy_startup');
      addTearDown(() => tmp.delete(recursive: true));
      final support = await createCacheTestRoot('media_legacy_support');
      addTearDown(() => support.delete(recursive: true));
      _useLegacyImageCacheRoots([tmp]);
      final sha = sha256.convert(utf8.encode('https://planka.example#startup'));
      final legacy = Directory(p.join(tmp.path, 'planka-images-$sha'))
        ..createSync();
      final realDelete = legacyEntryDelete;
      addTearDown(() => legacyEntryDelete = realDelete);
      legacyEntryDelete = (entry) async {
        throw FileSystemException('delete denied', entry.path);
      };
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        return switch (call.method) {
          'getApplicationSupportDirectory' => support.path,
          'getTemporaryDirectory' => tmp.path,
          _ => null,
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final messages = <String>[];
      final previousDebugPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) messages.add(message);
      };
      addTearDown(() => debugPrint = previousDebugPrint);

      await expectLater(purgeLegacyLinuxImageCache(), completes);
      // The failure is logged through debugPrint, which release builds keep.
      expect(
        messages,
        contains(startsWith('legacy image cache purge incomplete')),
      );
      expect(legacy.existsSync(), isTrue);

      // The next launch retries the entry once its removal succeeds.
      legacyEntryDelete = realDelete;
      await expectLater(purgeLegacyLinuxImageCache(), completes);
      expect(legacy.existsSync(), isFalse);
    },
  );

  test(
    'startup legacy image purge runs after a failed shared board migration',
    () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final root = await createCacheTestRoot('media_failed_board_migration');
      addTearDown(() => root.delete(recursive: true));
      final sharedDataHome = Directory(p.join(root.path, 'shared'))
        ..createSync();
      final support = Directory(
        p.join(sharedDataHome.path, 'app.planka.planka_app'),
      )..createSync(recursive: true);
      final board = Directory(
        p.join(support.path, 'envelope_cache', 'account-a'),
      )..createSync(recursive: true);
      File(p.join(board.path, 'board.json')).writeAsStringSync('legacy board');
      final fallback = Directory(p.join(root.path, 'private-fallback'));
      final legacyRoot = Directory(p.join(root.path, 'legacy-root'))
        ..createSync();
      final temporary = Directory(p.join(root.path, 'temporary'))..createSync();
      _useLegacyImageCacheRoots([legacyRoot]);
      const oldAccount = 'https://planka.example#failed-board-migration';
      final oldNamespace = Directory(
        p.join(
          legacyRoot.path,
          'planka-images-${sha256.convert(utf8.encode(oldAccount))}',
        ),
      )..createSync();
      final oldImage = File(p.join(oldNamespace.path, 'image.bin'))
        ..writeAsStringSync('old image');

      final realPlatform = cachePlatformName;
      final realDataHome = linuxXdgDataHomePath;
      final realSharedRoots = cacheSharedTemporaryRoots;
      final realFallback = cacheFallbackDirectory;
      final realOwnershipProcess = cacheOwnershipProcess;
      addTearDown(() {
        cachePlatformName = realPlatform;
        linuxXdgDataHomePath = realDataHome;
        cacheSharedTemporaryRoots = realSharedRoots;
        cacheFallbackDirectory = realFallback;
        cacheOwnershipProcess = realOwnershipProcess;
      });
      cachePlatformName = () => 'linux';
      linuxXdgDataHomePath = () => sharedDataHome.path;
      cacheSharedTemporaryRoots = () => [sharedDataHome.path];
      cacheFallbackDirectory = (appName) async => fallback;
      final uid = (await Process.run('id', ['-u'])).stdout as String;
      final statPaths = <String>[];
      cacheOwnershipProcess = (executable, arguments) async {
        if (executable == 'id') return ProcessResult(0, 0, uid, '');
        final paths = arguments.skip(3).toList();
        statPaths.addAll(paths);
        if (paths.contains(p.join(support.path, 'envelope_cache'))) {
          return ProcessResult(0, 1, '', 'stat denied');
        }
        return ProcessResult(
          0,
          0,
          List.filled(paths.length, uid.trim()).join('\n'),
          '',
        );
      };

      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        return switch (call.method) {
          'getTemporaryDirectory' => temporary.path,
          _ => null,
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      await expectLater(
        prepareCacheSupportDirectory(),
        throwsA(isA<CachePermissionException>()),
      );
      expect(statPaths, contains(p.join(support.path, 'envelope_cache')));
      expect(oldImage.existsSync(), isTrue);

      await purgeLegacyLinuxImageCache();

      expect(statPaths, contains(oldNamespace.path));
      expect(statPaths, contains(oldImage.path));
      expect(oldImage.existsSync(), isFalse);
      expect(oldNamespace.existsSync(), isFalse);
    },
  );

  test('startup defers cleanup until a shared TMPDIR is sticky', () async {
    if (!Platform.isLinux) return;
    TestWidgetsFlutterBinding.ensureInitialized();
    final root = await createCacheTestRoot('media_sticky_tmpdir');
    addTearDown(() => root.delete(recursive: true));
    final tmp = Directory(p.join(root.path, 'tmp'))..createSync();
    final next = Directory(p.join(root.path, 'next'))..createSync();
    final support = Directory(p.join(root.path, 'support'))..createSync();
    final namespace = Directory(p.join(tmp.path, 'planka-images-${'a' * 64}'))
      ..createSync();
    final image = File(p.join(namespace.path, 'image.bin'))
      ..writeAsStringSync('keep');
    final loose = File(p.join(tmp.path, 'planka-images-${'b' * 64}'))
      ..writeAsStringSync('keep');
    final realFallback = cacheFallbackDirectory;
    final realDebugPrint = debugPrint;
    addTearDown(() {
      cacheFallbackDirectory = realFallback;
      debugPrint = realDebugPrint;
      resetCachePermissionProcessStateForTesting();
    });
    cacheFallbackDirectory = (name) async =>
        Directory(p.join(root.path, '.cache', name));
    final messages = <String>[];
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) messages.add(message);
    };
    _mockPathProvider(support, tmp);
    expect((await Process.run('chmod', ['0777', tmp.path])).exitCode, 0);

    await purgeLegacyLinuxImageCache();

    expect(namespace.existsSync(), isTrue);
    expect(image.readAsStringSync(), 'keep');
    expect(loose.readAsStringSync(), 'keep');
    expect(messages, contains(startsWith('legacy cache entry not removed')));

    resetCachePermissionProcessStateForTesting();
    _mockPathProvider(support, next);
    await purgeLegacyLinuxImageCache();
    expect(image.readAsStringSync(), 'keep');
    expect(loose.readAsStringSync(), 'keep');

    expect((await Process.run('chmod', ['1777', tmp.path])).exitCode, 0);
    resetCachePermissionProcessStateForTesting();
    await purgeLegacyLinuxImageCache();
    expect(namespace.existsSync(), isFalse);
    expect(loose.existsSync(), isFalse);
  });

  test('sticky TMPDIR must belong to root or the current user', () async {
    if (!Platform.isLinux) return;
    final tmp = await createCacheTestRoot('media_sticky_owner');
    addTearDown(() => tmp.delete(recursive: true));
    final namespace = Directory(p.join(tmp.path, 'planka-images-${'a' * 64}'))
      ..createSync();
    final image = File(p.join(namespace.path, 'image.bin'))
      ..writeAsStringSync('keep');
    expect((await Process.run('chmod', ['1777', tmp.path])).exitCode, 0);
    final realOwnership = cacheOwnershipProcess;
    addTearDown(() => cacheOwnershipProcess = realOwnership);
    var parentUid = '1002';
    var entryUid = '1001';
    cacheOwnershipProcess = (executable, arguments) async {
      if (executable == 'id') return ProcessResult(0, 0, '1001', '');
      final owners = arguments.skip(3).map((path) {
        return path == tmp.path ? parentUid : entryUid;
      });
      return ProcessResult(0, 0, owners.join('\n'), '');
    };

    await expectLater(
      removeLegacyImageCache(tmp),
      throwsA(isA<CachePurgeException>()),
    );
    expect(image.readAsStringSync(), 'keep');

    parentUid = '0';
    entryUid = '0';
    await expectLater(
      removeLegacyImageCache(tmp),
      throwsA(isA<CachePurgeException>()),
    );
    expect(image.readAsStringSync(), 'keep');

    entryUid = '1001';
    await removeLegacyImageCache(tmp);
    expect(namespace.existsSync(), isFalse);
  });

  test('cleanup defers files inside a writable legacy namespace', () async {
    if (!Platform.isLinux) return;
    final tmp = await createCacheTestRoot('media_writable_namespace');
    addTearDown(() => tmp.delete(recursive: true));
    final namespace = Directory(p.join(tmp.path, 'planka-images-${'a' * 64}'))
      ..createSync();
    final image = File(p.join(namespace.path, 'image.bin'))
      ..writeAsStringSync('keep');
    expect((await Process.run('chmod', ['0777', namespace.path])).exitCode, 0);

    await expectLater(
      removeLegacyImageCache(tmp),
      throwsA(isA<CachePurgeException>()),
    );
    expect(image.readAsStringSync(), 'keep');
  });

  test('startup removes a legacy copy under a nested TMPDIR', () async {
    if (!Platform.isLinux) return;
    TestWidgetsFlutterBinding.ensureInitialized();
    final root = await createCacheTestRoot('media_nested_tmpdir');
    addTearDown(() => root.delete(recursive: true));
    final namespace = 'planka-images-${'a' * 64}';
    final support = Directory(p.join(root.path, namespace, 'support'))
      ..createSync(recursive: true);
    final tmp = Directory(p.join(support.path, 'tmp'))..createSync();
    final legacy = Directory(p.join(tmp.path, namespace))..createSync();
    File(p.join(legacy.path, 'image.bin')).writeAsStringSync('legacy');
    final live = File(p.join(support.path, namespace, 'image.bin'))
      ..createSync(recursive: true)
      ..writeAsStringSync('live');
    _mockPathProvider(support, tmp);
    _useLegacyImageCacheRoots([root]);

    await purgeLegacyLinuxImageCache();

    expect(live.readAsStringSync(), 'live');
    expect(legacy.existsSync(), isFalse);
  });

  test('startup preserves entries inside active cache trees', () async {
    if (!Platform.isLinux) return;
    TestWidgetsFlutterBinding.ensureInitialized();
    final support = await createCacheTestRoot('media_cache_subtrees');
    addTearDown(() => support.delete(recursive: true));
    final namespace = 'planka-images-${'a' * 64}';
    for (final name in [namespace, 'envelope_cache']) {
      final tmp = Directory(p.join(support.path, name, 'tmp'))
        ..createSync(recursive: true);
      final live = File(p.join(tmp.path, namespace, 'data'))
        ..createSync(recursive: true)
        ..writeAsStringSync('live');
      _mockPathProvider(support, tmp);
      await purgeLegacyLinuxImageCache();
      expect(live.readAsStringSync(), 'live');
    }
  });

  test('retries a failed custom TMPDIR entry after switching paths', () async {
    if (!Platform.isLinux) return;
    TestWidgetsFlutterBinding.ensureInitialized();
    final root = await createCacheTestRoot('media_retry_tmpdir');
    addTearDown(() => root.delete(recursive: true));
    final first = Directory(p.join(root.path, 'first'))..createSync();
    final next = Directory(p.join(root.path, 'next'))..createSync();
    final support = Directory(p.join(root.path, 'support'))..createSync();
    final realDelete = legacyEntryDelete;
    final realFallback = cacheFallbackDirectory;
    addTearDown(() {
      legacyEntryDelete = realDelete;
      cacheFallbackDirectory = realFallback;
      resetCachePermissionProcessStateForTesting();
    });
    final cacheRoot = Directory(p.join(root.path, '.cache'));
    cacheFallbackDirectory = (_) async =>
        Directory(p.join(cacheRoot.path, 'app.planka.planka_app'));
    _mockPathProvider(support, first);
    final entry = Directory(p.join(first.path, 'planka-images-${'a' * 64}'))
      ..createSync();
    legacyEntryDelete = (entry) async => throw FileSystemException('busy');
    await purgeLegacyLinuxImageCache();
    expect(entry.existsSync(), isTrue);
    final registry = Directory(
      p.join(cacheRoot.path, '.planka-pending-image-deletes'),
    );
    final marker = registry.listSync().single;
    expect(FileStat.statSync(cacheRoot.path).mode & 0x1FF, 0x1C0);
    expect(FileStat.statSync(registry.path).mode & 0x1FF, 0x1C0);
    expect(FileStat.statSync(marker.path).mode & 0x1FF, 0x180);

    legacyEntryDelete = realDelete;
    final unrelated = Directory(p.join(first.path, 'planka-images-${'b' * 64}'))
      ..createSync();
    resetCachePermissionProcessStateForTesting();
    _mockPathProvider(first, next);
    await purgeLegacyLinuxImageCache();
    expect(entry.existsSync(), isTrue, reason: 'active support directory');

    resetCachePermissionProcessStateForTesting();
    _mockPathProvider(entry, next);
    await purgeLegacyLinuxImageCache();
    expect(entry.existsSync(), isTrue, reason: 'entry became active support');

    resetCachePermissionProcessStateForTesting();
    _mockPathProvider(support, next);
    final realOwnership = cacheOwnershipProcess;
    simulateForeignOwner(entry.path);
    await purgeLegacyLinuxImageCache();
    expect(entry.existsSync(), isTrue, reason: 'foreign-owned replacement');
    cacheOwnershipProcess = realOwnership;
    resetCachePermissionProcessStateForTesting();
    await purgeLegacyLinuxImageCache();
    expect(entry.existsSync(), isFalse);
    expect(marker.existsSync(), isFalse);
    expect(unrelated.existsSync(), isTrue);

    entry.createSync();
    resetCachePermissionProcessStateForTesting();
    await purgeLegacyLinuxImageCache();
    expect(entry.existsSync(), isTrue);
  });

  for (final restorePrivacy in [false, true]) {
    test('retries a changed TMPDIR with shared ~/.cache '
        '(privacy restored: $restorePrivacy)', () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final root = await createCacheTestRoot('media_shared_cache_retry');
      addTearDown(() => root.delete(recursive: true));
      final cache = Directory(p.join(root.path, '.cache'))..createSync();
      expect((await Process.run('chmod', ['777', cache.path])).exitCode, 0);
      final data = Directory(p.join(root.path, 'xdg'))..createSync();
      final support = Directory(p.join(data.path, 'app.planka.planka_app'))
        ..createSync();
      final first = Directory(p.join(root.path, 'first'))..createSync();
      final next = Directory(p.join(root.path, 'next'))..createSync();
      final entry = Directory(p.join(first.path, 'planka-images-${'a' * 64}'))
        ..createSync();
      final image = File(p.join(entry.path, 'image.bin'))
        ..writeAsStringSync('old');
      final realHome = homeDirectory;
      final realXdg = linuxXdgDataHomePath;
      final realFallback = cacheFallbackDirectory;
      final realDelete = legacyEntryDelete;
      addTearDown(() {
        homeDirectory = realHome;
        linuxXdgDataHomePath = realXdg;
        cacheFallbackDirectory = realFallback;
        legacyEntryDelete = realDelete;
        resetCachePermissionProcessStateForTesting();
      });
      homeDirectory = () => root.path;
      linuxXdgDataHomePath = () => data.path;
      cacheFallbackDirectory = originalFallbackDirectory;
      _mockPathProvider(support, first);
      legacyEntryDelete = (entry) async => throw FileSystemException('busy');
      await purgeLegacyLinuxImageCache();
      expect(image.readAsStringSync(), 'old');
      expect(cache.listSync(), isEmpty);
      final registry = Directory(
        p.join(root.path, '.local', 'share', '.planka-pending-image-deletes'),
      );
      final marker = registry.listSync().single;
      expect(registry.statSync().mode & 0x1FF, 0x1C0);
      expect(marker.statSync().mode & 0x1FF, 0x180);

      legacyEntryDelete = realDelete;
      final unrelated = Directory(
        p.join(first.path, 'planka-images-${'b' * 64}'),
      )..createSync();
      if (restorePrivacy) {
        expect((await Process.run('chmod', ['700', cache.path])).exitCode, 0);
      }
      resetCachePermissionProcessStateForTesting();
      _mockPathProvider(support, next);
      await purgeLegacyLinuxImageCache();
      expect(entry.existsSync(), isFalse);
      expect(marker.existsSync(), isFalse);
      expect(unrelated.existsSync(), isTrue);
    });
  }

  test('startup purge removes old shared cache after TMPDIR changes', () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final oldShared = await createCacheTestRoot('media_old_shared_tmp');
      addTearDown(() => oldShared.delete(recursive: true));
      final customTmp = await createCacheTestRoot('media_changed_tmpdir');
      addTearDown(() => customTmp.delete(recursive: true));
      final support = await createCacheTestRoot('media_changed_support');
      addTearDown(() => support.delete(recursive: true));
      _useLegacyImageCacheRoots([oldShared]);
      final oldAccount = 'https://planka.example#old-tmpdir-$pid';
      final oldNamespace = Directory(
        p.join(
          oldShared.path,
          'planka-images-${sha256.convert(utf8.encode(oldAccount))}',
        ),
      )..createSync();
      File(p.join(oldNamespace.path, 'image.bin')).writeAsStringSync('old');
      const newAccount = 'https://planka.example#new-tmpdir';
      final newNamespace = Directory(
        p.join(
          customTmp.path,
          'planka-images-${sha256.convert(utf8.encode(newAccount))}',
        ),
      )..createSync();
      File(p.join(newNamespace.path, 'image.bin')).writeAsStringSync('new');
      addTearDown(() {
        if (oldNamespace.existsSync()) oldNamespace.deleteSync(recursive: true);
      });
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        return switch (call.method) {
          'getApplicationSupportDirectory' => support.path,
          'getTemporaryDirectory' => customTmp.path,
          _ => null,
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      await purgeLegacyLinuxImageCache();

      expect(oldNamespace.existsSync(), isFalse);
      expect(newNamespace.existsSync(), isFalse);
  });

  test(
    'startup purge removes old /var/tmp cache when TMPDIR returns to /tmp',
    () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final oldShared = await createCacheTestRoot('media_old_var_tmp');
      addTearDown(() => oldShared.delete(recursive: true));
      final temporary = await createCacheTestRoot('media_returned_tmp');
      addTearDown(() => temporary.delete(recursive: true));
      final support = await createCacheTestRoot('media_returned_support');
      addTearDown(() => support.delete(recursive: true));
      _useLegacyImageCacheRoots([oldShared]);
      final oldAccount = 'https://planka.example#old-var-tmp-$pid';
      final oldNamespace = Directory(
        p.join(
          oldShared.path,
          'planka-images-${sha256.convert(utf8.encode(oldAccount))}',
        ),
      )..createSync();
      final oldImage = File(p.join(oldNamespace.path, 'image.bin'))
        ..writeAsStringSync('old');
      addTearDown(() {
        if (oldNamespace.existsSync()) oldNamespace.deleteSync(recursive: true);
      });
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

      await purgeLegacyLinuxImageCache();

      expect(oldImage.existsSync(), isFalse);
      expect(oldNamespace.existsSync(), isFalse);
    },
  );

  test(
    'startup purge preserves the active cache when temporary and support paths match',
    () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      const account = 'https://planka.example#active-temp-cache';
      const imageUrl = 'https://planka.example/media/active-cache.png';
      final support = await createCacheTestRoot('media_active_temp');
      addTearDown(() => support.delete(recursive: true));
      _mockPathProvider(support, support);
      _useLegacyImageCacheRoots([support]);
      final firstService = _RecordingFileService();
      final firstCache = AccountImageCacheManager(fileService: firstService);
      var firstDisposed = false;
      addTearDown(() async {
        if (!firstDisposed) await firstCache.dispose();
      });
      final key = plankaImageCacheKey(account, imageUrl);
      final cached = await firstCache
          .forAccount(account)
          .getSingleFile(imageUrl, key: key);
      expect(firstService.requests, 1);
      await firstCache.dispose();
      firstDisposed = true;

      await purgeLegacyLinuxImageCache();

      expect(File(cached.path).existsSync(), isTrue);
      final secondService = _RecordingFileService();
      final coldCache = AccountImageCacheManager(fileService: secondService);
      addTearDown(coldCache.dispose);
      final offline = await coldCache
          .forAccount(account)
          .getSingleFile(imageUrl, key: key);

      expect(secondService.requests, 0);
      expect(offline.readAsStringSync(), 'media');
    },
  );

  test(
    'a failed support lookup defers the active temporary path until offline relaunch',
    () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      const account = 'https://planka.example#failed-support-lookup';
      const imageUrl = 'https://planka.example/media/failed-support-lookup.png';
      final support = await createCacheTestRoot('media_failed_support_lookup');
      addTearDown(() => support.delete(recursive: true));
      final legacyRoot = await Directory.systemTemp.createTemp(
        'media_failed_support_legacy',
      );
      addTearDown(() => legacyRoot.delete(recursive: true));
      _useLegacyImageCacheRoots([legacyRoot]);
      final oldNamespace = Directory(
        p.join(
          legacyRoot.path,
          'planka-images-${sha256.convert(utf8.encode(account))}',
        ),
      )..createSync();
      File(p.join(oldNamespace.path, 'image.bin')).writeAsStringSync('old');
      _mockPathProvider(support, support);
      final firstService = _RecordingFileService();
      final firstCache = AccountImageCacheManager(fileService: firstService);
      var firstDisposed = false;
      addTearDown(() async {
        if (!firstDisposed) await firstCache.dispose();
      });
      final key = plankaImageCacheKey(account, imageUrl);
      final cached = await firstCache
          .forAccount(account)
          .getSingleFile(imageUrl, key: key);
      expect(firstService.requests, 1);
      await firstCache.dispose();
      firstDisposed = true;

      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        return switch (call.method) {
          'getApplicationSupportDirectory' => throw StateError(
            'support lookup failed',
          ),
          'getTemporaryDirectory' => support.path,
          _ => null,
        };
      });
      await purgeLegacyLinuxImageCache();

      expect(oldNamespace.existsSync(), isFalse);
      expect(File(cached.path).existsSync(), isTrue);

      messenger.setMockMethodCallHandler(channel, (call) async {
        return switch (call.method) {
          'getApplicationSupportDirectory' => support.path,
          'getTemporaryDirectory' => support.path,
          _ => null,
        };
      });
      await purgeLegacyLinuxImageCache();
      final offlineService = _RecordingFileService();
      final offlineCache = AccountImageCacheManager(
        fileService: offlineService,
      );
      addTearDown(offlineCache.dispose);
      final offline = await offlineCache
          .forAccount(account)
          .getSingleFile(imageUrl, key: key);

      expect(offlineService.requests, 0);
      expect(offline.readAsStringSync(), 'media');
    },
  );

  test(
    'the default metadata index is owner-only in the application support directory',
    () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final root = await createCacheTestRoot('media_metadata_modes');
      addTearDown(() => root.delete(recursive: true));
      final support = Directory(p.join(root.path, 'support'))..createSync();
      await Process.run('chmod', ['755', support.path]);
      const account = 'https://planka.example#default-metadata';
      final namespace = 'planka-images-${sha256.convert(utf8.encode(account))}';
      final index = File(p.join(support.path, '$namespace.json'))
        ..writeAsStringSync('[]');
      await Process.run('chmod', ['644', index.path]);
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        return switch (call.method) {
          'getApplicationSupportDirectory' => support.path,
          _ => null,
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final cache = AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(),
        cacheLocation: _cacheLocationFor(support),
        fileService: _RecordingFileService(),
      );
      addTearDown(cache.dispose);
      const imageUrl = 'https://planka.example/attachments/4/cover.png';

      await cache
          .forAccount(account)
          .getSingleFile(imageUrl, key: plankaImageCacheKey(account, imageUrl));

      expect(FileStat.statSync(support.path).mode & 0x1FF, 0x1C0);
      expect(FileStat.statSync(index.path).mode & 0x1FF, 0x180);
    },
  );

  test(
    'a fresh default metadata index is created owner-only on first use',
    () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final root = await createCacheTestRoot('media_fresh_index');
      addTearDown(() => root.delete(recursive: true));
      final support = Directory(p.join(root.path, 'support'))..createSync();
      await Process.run('chmod', ['755', support.path]);
      const account = 'https://planka.example#fresh-index';
      final namespace = 'planka-images-${sha256.convert(utf8.encode(account))}';
      final index = File(p.join(support.path, '$namespace.json'));
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        return switch (call.method) {
          'getApplicationSupportDirectory' => support.path,
          _ => null,
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final cache = AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(),
        cacheLocation: _cacheLocationFor(support),
        fileService: _RecordingFileService(),
      );
      addTearDown(cache.dispose);
      const imageUrl = 'https://planka.example/attachments/5/cover.png';

      await cache
          .forAccount(account)
          .getSingleFile(imageUrl, key: plankaImageCacheKey(account, imageUrl));

      expect(index.existsSync(), isTrue);
      expect(FileStat.statSync(index.path).mode & 0x1FF, 0x180);
      expect(FileStat.statSync(support.path).mode & 0x1FF, 0x1C0);
    },
  );

  test('a delayed Linux index save recreates the file owner-only', () async {
    if (!Platform.isLinux) return;
    TestWidgetsFlutterBinding.ensureInitialized();
    final root = await createCacheTestRoot('media_delayed_index_mode');
    addTearDown(() => root.delete(recursive: true));
    final support = Directory(p.join(root.path, 'support'))..createSync();
    _mockPathProvider(support, root);
    const account = 'https://planka.example#delayed-index-mode';
    const imageUrl = 'https://planka.example/media/delayed-index.png';
    final namespace = 'planka-images-${sha256.convert(utf8.encode(account))}';
    final index = File(p.join(support.path, '$namespace.json'));
    final cache = AccountImageCacheManager(
      fileService: _RecordingFileService(),
    );
    addTearDown(cache.dispose);
    final handle = cache.forAccount(account);
    final key = plankaImageCacheKey(account, imageUrl);

    final clock = FakeAsync();
    await _withCacheTimers(
      clock,
      () => handle.putFile(
        imageUrl,
        Uint8List.fromList('cached'.codeUnits),
        key: key,
      ),
    );
    expect(index.existsSync(), isTrue);
    await index.delete();

    final recreated = support.watch().firstWhere((_) => index.existsSync());
    clock.flushTimers();
    await recreated.timeout(const Duration(seconds: 5));

    expect(index.existsSync(), isTrue);
    expect(FileStat.statSync(index.path).mode & 0x1FF, 0x180);
  });

  test(
    'a linked default index is rejected without changing its target',
    () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final root = await createCacheTestRoot('media_linked_index');
      addTearDown(() => root.delete(recursive: true));
      final support = Directory(p.join(root.path, 'support'))..createSync();
      final target = File(p.join(root.path, 'unrelated.json'))
        ..writeAsStringSync('{"preserve":"exact bytes"}');
      const account = 'https://planka.example#linked-index';
      const imageUrl = 'https://planka.example/media/linked-index.png';
      final namespace = 'planka-images-${sha256.convert(utf8.encode(account))}';
      final index = p.join(support.path, '$namespace.json');
      Link(index).createSync(target.path);
      _mockPathProvider(support, root);
      final cache = AccountImageCacheManager(
        fileService: _RecordingFileService(),
      );

      await expectLater(
        cache
            .forAccount(account)
            .getSingleFile(
              imageUrl,
              key: plankaImageCacheKey(account, imageUrl),
            ),
        throwsA(isA<CacheOperationException>()),
      );

      await cache.dispose();
      expect(target.readAsStringSync(), '{"preserve":"exact bytes"}');
    },
  );

  test('the macOS metadata database and its sidecars are owner-only', () async {
      if (!Platform.isMacOS) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      // The host test run has no native sqflite plugin, so the metadata
      // database needs the FFI factory before CacheObjectProvider can open it.
      databaseFactory = databaseFactoryFfi;
      final root = await createCacheTestRoot('media_macos_index');
      addTearDown(() => root.delete(recursive: true));
      final support = Directory(p.join(root.path, 'support'))..createSync();
      await Process.run('chmod', ['755', support.path]);
      const account = 'https://planka.example#macos-index';
      final namespace = 'planka-images-${sha256.convert(utf8.encode(account))}';
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        return switch (call.method) {
          'getApplicationSupportDirectory' => support.path,
          _ => null,
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final cache = AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(),
        cacheLocation: _cacheLocationFor(support),
        fileService: _RecordingFileService(),
      );
      addTearDown(cache.dispose);
      const imageUrl = 'https://planka.example/attachments/6/cover.png';

      await cache
          .forAccount(account)
          .getSingleFile(imageUrl, key: plankaImageCacheKey(account, imageUrl));

      final database = File(p.join(support.path, '$namespace.db'));
      expect(database.existsSync(), isTrue);
      expect(FileStat.statSync(support.path).mode & 0x1FF, 0x1C0);
      expect(FileStat.statSync(database.path).mode & 0x1FF, 0x180);
      // SQLite creates -wal and -shm only in WAL journal mode, which the
      // store does not select, so a sidecar is checked only when present.
      for (final suffix in const ['-wal', '-shm']) {
        final sidecar = File('${database.path}$suffix');
        if (!sidecar.existsSync()) continue;
        expect(
          FileStat.statSync(sidecar.path).mode & 0x1FF,
          0x180,
          reason: suffix,
        );
      }
  });

  test(
    'an absent macOS cache base is created owner-only before its namespace',
    () async {
      final realPlatform = cachePlatformName;
      addTearDown(() => cachePlatformName = realPlatform);
      cachePlatformName = () => 'macos';
      final root = await createCacheTestRoot('media_macos_base_mode');
      addTearDown(() => root.delete(recursive: true));
      final base = Directory(p.join(root.path, 'Library', 'Caches', 'planka'));
      final metadata = Directory(p.join(root.path, 'metadata'))..createSync();
      const account = 'https://planka.example#macos-base-mode';
      const imageUrl = 'https://planka.example/media/macos-base-mode.png';
      final namespace = Directory(
        p.join(
          base.path,
          'planka-images-${sha256.convert(utf8.encode(account))}',
        ),
      );
      final cache = AccountImageCacheManager(
        cacheLocation: _cacheLocationFor(base),
        createRepository: (name) => JsonCacheInfoRepository.withFile(
          File(p.join(metadata.path, '$name.json')),
        ),
        fileService: _RecordingFileService(),
      );
      addTearDown(cache.dispose);

      await cache
          .forAccount(account)
          .getSingleFile(imageUrl, key: plankaImageCacheKey(account, imageUrl));

      expect(FileStat.statSync(base.path).mode & 0x1FF, 0x1C0);
      expect(FileStat.statSync(namespace.path).mode & 0x1FF, 0x1C0);
    },
  );

  test(
    'a failed namespace chmod settles the request and purge runs after recovery',
    () async {
      if (!(Platform.isLinux || Platform.isMacOS)) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      databaseFactory = databaseFactoryFfi;
      final root = await Directory.systemTemp.createTemp('media_ns_chmod');
      addTearDown(() => root.delete(recursive: true));
      final metadata = Directory(p.join(root.path, 'metadata'))..createSync();
      final lifecycle = AccountCacheLifecycle();
      final cache = AccountImageCacheManager(
        lifecycle: lifecycle,
        cacheLocation: _cacheLocationFor(root),
        createRepository: (namespace) => JsonCacheInfoRepository.withFile(
          File(p.join(metadata.path, '$namespace.json')),
        ),
        fileService: _RecordingFileService(),
      );
      addTearDown(cache.dispose);
      const account = 'https://planka.example#namespace-chmod';
      const imageUrl = 'https://planka.example/attachments/7/cover.png';
      final key = plankaImageCacheKey(account, imageUrl);
      final namespace = p.join(
        root.path,
        'planka-images-${sha256.convert(utf8.encode(account))}',
      );
      _forceModeAtPermissionCheck((path) => path == namespace, '0755');
      final realChmod = chmodProcess;
      addTearDown(() => chmodProcess = realChmod);
      var denied = true;
      chmodProcess = (executable, arguments) async {
        if (denied && arguments.last == namespace) {
          return ProcessResult(0, 1, '', 'chmod: Operation not permitted');
        }
        return realChmod(executable, arguments);
      };

      final failure = await cache
          .forAccount(account)
          .getSingleFile(imageUrl, key: key)
          .then<Object?>((_) => null, onError: (Object error) => error)
          .timeout(const Duration(seconds: 10));
      expect(failure, isA<CacheOperationException>());

      denied = false;
      await cache.purgeAccount(account);
      lifecycle.completeRemoval(account);
      lifecycle.reopen(account);
      final recovered = await cache
          .forAccount(account)
          .getSingleFile(imageUrl, key: key);
      expect(FileStat.statSync(namespace).mode & 0x1FF, 0x1C0);
      expect(FileStat.statSync(recovered.path).mode & 0x1FF, 0x180);
    },
  );

  test(
    'a cache location resolution failure uses the lifecycle write gate',
    () async {
      if (!(Platform.isLinux || Platform.isMacOS)) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final root = await createCacheTestRoot('media_location_resolution');
      addTearDown(() => root.delete(recursive: true));
      final support = Directory(p.join(root.path, 'support'))..createSync();
      final metadata = Directory(p.join(root.path, 'metadata'))..createSync();
      final indexPath = p.join(metadata.path, 'images.json');
      const account = 'https://planka.example#location-resolution';
      const imageUrl = 'https://planka.example/attachments/7/cover.png';
      final key = plankaImageCacheKey(account, imageUrl);
      final resolutionError = CachePermissionFailure(
        'Image cache location cannot be resolved',
      );
      var failBasePath = false;
      final failingSupport = _TogglePathDirectory(
        support.path,
        () => failBasePath,
        resolutionError,
      );
      final seedRepository = JsonCacheInfoRepository.withFile(File(indexPath));
      final fileService = _RecordingFileService();
      final cache = AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(),
        cacheLocation: _cacheLocationFor(failingSupport),
        createRepository: (_) => seedRepository,
        fileService: fileService,
      );
      addTearDown(cache.dispose);
      final handle = cache.forAccount(account);
      await handle.getSingleFile(imageUrl, key: key);
      final cacheObject = await seedRepository.get(key);
      expect(cacheObject, isNotNull);

      expect(p.isAbsolute(cacheObject!.relativePath), isFalse);
      final relativeFile = File(cacheObject.relativePath);
      expect(relativeFile.existsSync(), isFalse);
      relativeFile.writeAsStringSync('wrong working-directory file');
      addTearDown(() async {
        if (await relativeFile.exists()) await relativeFile.delete();
      });

      failBasePath = true;
      await expectLater(
        handle.putFile(
          'https://planka.example/attachments/8/new.png',
          Uint8List.fromList('new'.codeUnits),
          key: 'new-image',
        ),
        throwsA(isA<CacheOperationException>()),
      );
      expect(await relativeFile.readAsString(), 'wrong working-directory file');
      expect(fileService.requests, 1);
    },
  );

  test('a failed namespace walk stays memoized across requests', () async {
      if (!(Platform.isLinux || Platform.isMacOS)) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final root = await createCacheTestRoot('media_ns_walk_failure');
      addTearDown(() => root.delete(recursive: true));
      final metadata = Directory(p.join(root.path, 'metadata'))..createSync();
      const account = 'https://planka.example#namespace-walk-failure';
      final namespace = Directory(
        p.join(
          root.path,
          'planka-images-${sha256.convert(utf8.encode(account))}',
        ),
      )..createSync();
      final legacyFile = File(p.join(namespace.path, 'legacy.bin'))
        ..writeAsStringSync('legacy');
      await Process.run('chmod', ['644', legacyFile.path]);
      AccountImageCacheManager createCache() => AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(),
        cacheLocation: _cacheLocationFor(root),
        createRepository: (name) => JsonCacheInfoRepository.withFile(
          File(p.join(metadata.path, '$name.json')),
        ),
        fileService: _RecordingFileService(),
      );
      final firstCache = createCache();
      addTearDown(firstCache.dispose);
      final realChmod = chmodProcess;
      addTearDown(() => chmodProcess = realChmod);
      var legacyChmodAttempts = 0;
      chmodProcess = (executable, arguments) async {
        if (arguments.contains(legacyFile.path)) {
          legacyChmodAttempts++;
          return ProcessResult(0, 1, '', 'chmod: Operation not permitted');
        }
        return realChmod(executable, arguments);
      };

      await expectLater(
        restrictCacheTreeOnce(namespace),
        throwsA(anything),
      );
      expect(legacyChmodAttempts, 1);

      await expectLater(
        restrictCacheTreeOnce(namespace),
        throwsA(anything),
      );
      expect(legacyChmodAttempts, 1);

      for (final index in [1, 2]) {
        final url = 'https://planka.example/attachments/$index/cover.png';
        final cached = await firstCache
            .forAccount(account)
            .getSingleFile(url, key: plankaImageCacheKey(account, url));
        expect(cached.readAsStringSync(), 'media');
      }
      expect(legacyChmodAttempts, 1);
      expect(FileStat.statSync(namespace.path).mode & 0x1FF, 0x1C0);
      expect(FileStat.statSync(legacyFile.path).mode & 0x1FF, 0x1A4);
    expect(
      File(p.join(namespace.path, '.cache-permissions-sweep-v1')).existsSync(),
      isFalse,
    );
  });

  test('a transient namespace create failure is retried', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final root = await createCacheTestRoot('media_retry_namespace_create');
    addTearDown(() => root.delete(recursive: true));
    final metadata = Directory(p.join(root.path, 'metadata'))..createSync();
    final realPlatform = cachePlatformName;
    addTearDown(() => cachePlatformName = realPlatform);
    cachePlatformName = () => 'android';
    final fileSystem = _PhasedFileSystem(
      _FilesystemPhases(),
      failFirstDirectoryCreateAt: root.path,
    );
    final cache = AccountImageCacheManager(
      lifecycle: AccountCacheLifecycle(),
      cacheLocation: _cacheLocationFor(root),
      createRepository: (name) => JsonCacheInfoRepository.withFile(
        File(p.join(metadata.path, '$name.json')),
      ),
      fileSystem: fileSystem,
      fileService: _RecordingFileService(),
    );
    addTearDown(cache.dispose);
    const account = 'https://planka.example#retry-namespace-create';
    final firstUrl = 'https://planka.example/attachments/1/retry.png';

    await expectLater(
      cache
          .forAccount(account)
          .getSingleFile(firstUrl, key: plankaImageCacheKey(account, firstUrl)),
      throwsA(isA<CacheOperationException>()),
    );
    expect(fileSystem.directoryCreateAttempts, 1);

    final secondUrl = 'https://planka.example/attachments/2/retry.png';
    final recovered = await cache
        .forAccount(account)
        .getSingleFile(secondUrl, key: plankaImageCacheKey(account, secondUrl));

    expect(recovered.readAsStringSync(), 'media');
    expect(fileSystem.directoryCreateAttempts, 2);
  });

  test(
    'a denied index chmod returns a cache error promptly and recovers',
    () async {
      if (!(Platform.isLinux || Platform.isMacOS)) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      databaseFactory = databaseFactoryFfi;
      final root = await createCacheTestRoot('media_index_chmod');
      addTearDown(() => root.delete(recursive: true));
      final support = Directory(p.join(root.path, 'support'))..createSync();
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
      final cache = AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(),
        fileService: _RecordingFileService(),
      );
      addTearDown(cache.dispose);
      const account = 'https://planka.example#index-chmod';
      const imageUrl = 'https://planka.example/attachments/8/cover.png';
      final key = plankaImageCacheKey(account, imageUrl);
      _forceModeAtPermissionCheck(
        (path) =>
            p.dirname(path) == support.path &&
            (p.basename(path).contains('.json') ||
                p.basename(path).contains('.db')) &&
            p.basename(path).endsWith('.tmp'),
        '0644',
      );
      final realChmod = chmodProcess;
      addTearDown(() => chmodProcess = realChmod);
      var denied = true;
      chmodProcess = (executable, arguments) async {
        final name = p.basename(arguments.last);
        // The index is published through a temporary sibling, so its chmod may
        // name either the index or that temporary file.
        if (denied && (name.contains('.json') || name.contains('.db'))) {
          return ProcessResult(0, 1, '', 'chmod: Operation not permitted');
        }
        return realChmod(executable, arguments);
      };

      final failure = await cache
          .forAccount(account)
          .getSingleFile(imageUrl, key: key)
          .then<Object?>((_) => null, onError: (Object error) => error)
          .timeout(const Duration(seconds: 10));
      expect(failure, isA<CacheOperationException>());

      denied = false;
      final recovered = await cache
          .forAccount(account)
          .getSingleFile(imageUrl, key: key);
      expect(FileStat.statSync(recovered.path).mode & 0x1FF, 0x180);
    },
  );

  test('an unexpected index open failure keeps its redacted cause', () async {
    if (!Platform.isLinux) return;
    TestWidgetsFlutterBinding.ensureInitialized();
    final root = await createCacheTestRoot('media_unexpected_open');
    addTearDown(() => root.delete(recursive: true));
    _mockPathProvider(root, root);
    final realFactory = indexStoreFactory;
    addTearDown(() => indexStoreFactory = realFactory);
    indexStoreFactory = (_) => throw StateError('unexpected token=secret123');
    final repository = ownerOnlyCacheInfoRepositoryForTesting('unexpected');
    await expectLater(
      repository.open(),
      throwsA(
        isA<CacheOperationException>()
            .having(
              (e) => e.operation,
              'operation',
              CacheOperation.openCacheInfo,
            )
            .having((e) => e.cause.errorType, 'cause', 'StateError')
            .having((e) => e.cause.message, 'message', contains('[REDACTED]')),
      ),
    );
  });

  test(
    'a store whose first open fails does not stall the next request',
    () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final root = await createCacheTestRoot('media_open_fail');
      addTearDown(() => root.delete(recursive: true));
      final support = Directory(p.join(root.path, 'support'))..createSync();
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
      final realFactory = indexStoreFactory;
      addTearDown(() => indexStoreFactory = realFactory);
      var created = 0;
      indexStoreFactory = (index) {
        created++;
        final file = File(index);
        return created == 1
            ? _FirstOpenFailsRepository(index)
            : JsonCacheInfoRepository.withFile(file);
      };
      final cache = AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(),
        fileService: _RecordingFileService(),
      );
      addTearDown(cache.dispose);
      const account = 'https://planka.example#open-fail';
      const imageUrl = 'https://planka.example/attachments/9/cover.png';
      final key = plankaImageCacheKey(account, imageUrl);

      // A request that arrives while the first open is in flight joins it and
      // fails with it; a request after that starts a new open. Either order is
      // allowed, so only a stall is a failure here.
      try {
        await cache
            .forAccount(account)
            .getSingleFile(imageUrl, key: key)
            .timeout(const Duration(seconds: 10));
      } on CacheOperationException {
        // The first open failed. The next request must recover.
      }
      final recovered = await cache
          .forAccount(account)
          .getSingleFile(imageUrl, key: key)
          .timeout(const Duration(seconds: 10));

      expect(FileStat.statSync(recovered.path).mode & 0x1FF, 0x180);
      expect(created, greaterThan(1));
    },
  );

  test(
    'a failed Linux index read retries without replacing offline metadata',
    () async {
      if (!Platform.isLinux) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      final root = await createCacheTestRoot('media_index_read_retry');
      addTearDown(() => root.delete(recursive: true));
      final support = Directory(p.join(root.path, 'support'))..createSync();
      final temporary = Directory(p.join(root.path, 'temporary'))..createSync();
      _mockPathProvider(support, temporary);
      const account = 'https://planka.example#index-read-retry';
      const imageUrl = 'https://planka.example/media/offline-after-retry.png';
      final key = plankaImageCacheKey(account, imageUrl);
      final namespace = 'planka-images-${sha256.convert(utf8.encode(account))}';
      final index = File(p.join(support.path, '$namespace.json'));

      final seed = AccountImageCacheManager(
        fileService: _RecordingFileService(),
      );
      final offlineImage = await seed
          .forAccount(account)
          .getSingleFile(imageUrl, key: key);
      await seed.dispose();
      final originalIndex = index.readAsStringSync();
      expect(jsonDecode(originalIndex), hasLength(1));

      final realRead = cacheIndexReadBytes;
      addTearDown(() => cacheIndexReadBytes = realRead);
      var reads = 0;
      var failReads = true;
      cacheIndexReadBytes = (file) async {
        reads++;
        if (failReads) {
          throw FileSystemException('temporary index read failure', file.path);
        }
        return realRead(file);
      };

      final repository = ownerOnlyCacheInfoRepositoryForTesting(namespace);
      expect(await repository.open(), isFalse);
      expect(reads, greaterThan(0));
      expect(index.readAsStringSync(), originalIndex);

      failReads = false;
      expect(await repository.open(), isTrue);
      final objects = await repository.getAllObjects();
      expect(objects, hasLength(1));
      expect(objects.single.key, key);
      expect(await offlineImage.readAsString(), 'media');
      await repository.close();
      final entries = jsonDecode(index.readAsStringSync()) as List<dynamic>;
      expect(entries, hasLength(1));
      expect((entries.single as Map<String, dynamic>)['key'], key);
      expect(reads, greaterThanOrEqualTo(2));
    },
  );

  test('invalid UTF-8 in a Linux index allows a download and cold hit', () async {
    if (!Platform.isLinux) return;
    final root = await createCacheTestRoot('media_index_invalid_utf8');
    addTearDown(() => root.delete(recursive: true));
    final support = Directory(p.join(root.path, 'support'))..createSync();
    _mockPathProvider(support, root);
    const account = 'https://planka.example#index-utf8';
    const url = 'https://planka.example/media/utf8.png';
    final key = plankaImageCacheKey(account, url);
    final namespace = 'planka-images-${sha256.convert(utf8.encode(account))}';
    final index = File(p.join(support.path, '$namespace.json'))
      ..writeAsBytesSync([0xff]);
    final service = _RecordingFileService();
    final cache = AccountImageCacheManager(fileService: service);
    final fetched = await cache.forAccount(account).getSingleFile(url, key: key);
    await cache.dispose();
    expect(service.requests, 1);
    final archived = support.listSync().whereType<File>().singleWhere(
      (file) => file.path.startsWith('${index.path}.corrupt-'),
    );
    expect(archived.readAsBytesSync(), [0xff]);
    expect(archived.statSync().mode & 0x1FF, 0x180);

    final cold = AccountImageCacheManager(fileService: service);
    final hit = await cold.forAccount(account).getFileFromCache(
      key,
      ignoreMemCache: true,
    );
    expect(hit?.file.path, fetched.path);
    expect(await hit?.file.readAsString(), 'media');
    expect(service.requests, 1);
    await cold.dispose();
  });

  test('malformed Linux index diagnostics redact cache contents', () async {
    if (!Platform.isLinux) return;
    TestWidgetsFlutterBinding.ensureInitialized();
    final root = await createCacheTestRoot('media_index_parse_redaction');
    addTearDown(() => root.delete(recursive: true));
    final support = Directory(p.join(root.path, 'support'))..createSync();
    final temporary = Directory(p.join(root.path, 'temporary'))..createSync();
    _mockPathProvider(support, temporary);
    const account = 'https://planka.example#index-parse-redaction';
    const imageUrl = 'https://planka.example/media/malformed-index.png';
    final namespace = 'planka-images-${sha256.convert(utf8.encode(account))}';
    File(
      p.join(support.path, '$namespace.json'),
    ).writeAsStringSync('[{"key":"token=private-index-canary",}]');
    final messages = <String>[];
    final realDebugPrint = debugPrint;
    final realFlutterError = FlutterError.onError;
    addTearDown(() {
      debugPrint = realDebugPrint;
      FlutterError.onError = realFlutterError;
    });
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) messages.add(message);
    };
    FlutterError.onError = (details) {
      messages.add(details.exceptionAsString());
    };

    final cache = AccountImageCacheManager(
      fileService: _RecordingFileService(),
    );
    await cache
        .forAccount(account)
        .getFileFromCache(
          plankaImageCacheKey(account, imageUrl),
          ignoreMemCache: true,
        );
    await cache.forAccount(account).putFile(
      'https://planka.example/media/after-corrupt-index.png',
      Uint8List.fromList([1]),
      key: plankaImageCacheKey(
        account,
        'https://planka.example/media/after-corrupt-index.png',
      ),
    );
    await cache.dispose();

    expect(messages.join('\n'), isNot(contains('private-index-canary')));
    expect(
      messages,
      contains(startsWith('cache index metadata could not be parsed')),
    );
    final archived = Directory(support.path)
        .listSync()
        .whereType<File>()
        .where(
          (file) =>
              p.basename(file.path).startsWith('$namespace.json.corrupt-'),
        )
        .toList();
    expect(archived, hasLength(1));
    if (cachePermissionsApply) {
      expect(FileStat.statSync(archived.single.path).mode & 0x1FF, 0x180);
    }
    expect(
      archived.single.readAsStringSync(),
      '[{"key":"token=private-index-canary",}]',
    );
    final repairedIndexFile = File(p.join(support.path, '$namespace.json'));
    final repairedIndex =
        jsonDecode(repairedIndexFile.readAsStringSync()) as List<dynamic>;
    expect(repairedIndex, hasLength(1));
  });

  test('a malformed Linux index entry does not discard valid entries', () async {
    if (!Platform.isLinux) return;
    TestWidgetsFlutterBinding.ensureInitialized();
    final root = await createCacheTestRoot('media_index_bad_entry');
    addTearDown(() => root.delete(recursive: true));
    final support = Directory(p.join(root.path, 'support'))..createSync();
    final temporary = Directory(p.join(root.path, 'temporary'))..createSync();
    _mockPathProvider(support, temporary);
    const namespace = 'planka-images-malformed-entry';
    final index = File(p.join(support.path, '$namespace.json'));
    final seed = ownerOnlyCacheInfoRepositoryForTesting(namespace);
    expect(await seed.open(), isTrue);
    final touched = DateTime.now();
    for (final name in ['broken', 'valid']) {
      await seed.insert(
        CacheObject(
          'https://planka.example/media/$name.png',
          key: name,
          relativePath: '$name.file',
          validTill: touched.add(const Duration(days: 1)),
          touched: touched,
          length: 1,
        ),
      );
    }
    await seed.close();
    final entries = jsonDecode(index.readAsStringSync()) as List<dynamic>;
    (entries.first as Map<String, dynamic>)['_id'] = 'malformed';
    index.writeAsStringSync(jsonEncode(entries));
    final messages = <String>[];
    final realDebugPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) messages.add(message);
    };
    addTearDown(() => debugPrint = realDebugPrint);

    final repository = ownerOnlyCacheInfoRepositoryForTesting(namespace);
    expect(await repository.open(), isTrue);
    final loaded = await repository.getAllObjects();
    expect(loaded, hasLength(1));
    expect(loaded.single.key, 'valid');
    expect(
      messages,
      contains(startsWith('cache index entry 0 could not be parsed')),
    );
    await repository.close();

    final persisted = jsonDecode(index.readAsStringSync()) as List<dynamic>;
    expect(persisted, hasLength(1));
    expect((persisted.single as Map<String, dynamic>)['key'], 'valid');
  });

  test(
    'an index whose open returns false fails every request until it opens',
    () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final root = await createCacheTestRoot('media_open_false');
      addTearDown(() => root.delete(recursive: true));
      final support = Directory(p.join(root.path, 'support'))..createSync();
      _mockPathProvider(support, root);
      final realFactory = indexStoreFactory;
      addTearDown(() => indexStoreFactory = realFactory);
      indexStoreFactory = (index) => _OpenReturnsFalseRepository(index);
      final fileService = _RecordingFileService();
      final cache = AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(),
        fileService: fileService,
      );
      addTearDown(cache.dispose);
      final messages = <String>[];
      final previousDebugPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) messages.add(message);
      };
      addTearDown(() => debugPrint = previousDebugPrint);
      const account = 'https://planka.example#open-false';
      const imageUrl = 'https://planka.example/attachments/10/cover.png';
      final key = plankaImageCacheKey(account, imageUrl);

      // The second request is the one that used to pass: the first left the
      // index marked open, so it skipped the check and reached the file service.
      final failures = <Object?>[];
      for (var attempt = 0; attempt < 2; attempt++) {
        final failure = await cache
            .forAccount(account)
            .getSingleFile(imageUrl, key: key)
            .then<Object?>((_) => null, onError: (Object error) => error)
            .timeout(const Duration(seconds: 10));
        failures.add(failure);
      }

      expect(failures, everyElement(isA<CacheOperationException>()));
      expect(
        failures.cast<CacheOperationException>(),
        everyElement(
          isA<CacheOperationException>()
              .having(
                (error) => error.operation,
                'operation',
                CacheOperation.openCacheInfo,
              )
              .having(
                (error) => error.cause.errorType,
                'cause type',
                'StateError',
              ),
        ),
      );
      expect(fileService.requests, 0);
      expect(
        messages.where(
          (message) => message.startsWith('cache index not opened'),
        ),
        hasLength(1),
      );
    },
  );

  test('a concurrent success preserves a failed open report', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final root = await createCacheTestRoot('media_open_race');
    addTearDown(() => root.delete(recursive: true));
    final support = Directory(p.join(root.path, 'support'))..createSync();
    _mockPathProvider(support, root);
    final failedOpenStarted = Completer<void>();
    final successfulOpenStarted = Completer<void>();
    final failedOpen = Completer<bool>();
    final successfulOpen = Completer<bool>();
    final repository = _ConcurrentOpenRepository(
      p.join(support.path, 'concurrent-open.json'),
      failedOpenStarted: failedOpenStarted,
      successfulOpenStarted: successfulOpenStarted,
      failedOpen: failedOpen,
      successfulOpen: successfulOpen,
    );
    final realFactory = indexStoreFactory;
    addTearDown(() => indexStoreFactory = realFactory);
    indexStoreFactory = (_) => repository;
    final messages = <String>[];
    final previousDebugPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) messages.add(message);
    };
    addTearDown(() => debugPrint = previousDebugPrint);
    final ownerOnly = ownerOnlyCacheInfoRepositoryForTesting('concurrent-open');

    expect(await ownerOnly.open(), isTrue);
    final failed = ownerOnly.open();
    await failedOpenStarted.future;
    final succeeded = ownerOnly.open();
    await successfulOpenStarted.future;
    failedOpen.complete(false);
    successfulOpen.complete(true);

    expect(await Future.wait([failed, succeeded]), [false, true]);
    expect(
      messages.where((message) => message.startsWith('cache index not opened')),
      hasLength(1),
    );
  });

  test(
    'a fetch right after the manager is built keeps connections balanced',
    () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final root = await createCacheTestRoot('media_overlap_open');
      addTearDown(() => root.delete(recursive: true));
      final support = Directory(p.join(root.path, 'support'))..createSync();
      _mockPathProvider(support, root);
      final stores = <JsonCacheInfoRepository>[];
      final realFactory = indexStoreFactory;
      addTearDown(() => indexStoreFactory = realFactory);
      indexStoreFactory = (index) {
        final store = JsonCacheInfoRepository.withFile(File(index));
        stores.add(store);
        return store;
      };
      const account = 'https://planka.example#overlap-open';
      const imageUrl = 'https://planka.example/media/overlap-open.png';
      final key = plankaImageCacheKey(account, imageUrl);

      final first = AccountImageCacheManager(
        fileService: _RecordingFileService(),
      );
      // Requested straight away, so it can share the library's first open
      // rather than follow it. Either order must leave the counts balanced.
      final fetched = await first
          .forAccount(account)
          .getSingleFile(imageUrl, key: key);
      expect(await fetched.readAsString(), 'media');
      await first.dispose();

      // Every counted connection was closed, so the last close flushed the
      // index and a relaunch finds the entry.
      expect(stores, hasLength(1));
      expect(stores.single.openConnections, 0);
      final relaunched = AccountImageCacheManager(
        fileService: _RecordingFileService(),
      );
      addTearDown(relaunched.dispose);
      expect(
        await relaunched
            .forAccount(account)
            .getFileFromCache(key, ignoreMemCache: true),
        isNotNull,
      );
    },
  );

  test('the index is checked once per open, not once per request', () async {
    if (!Platform.isLinux) return;
    const account = 'https://planka.example#readiness-repeat';
    final fixture = await _indexReadinessFixture(account);
    Future<File> fetch(String url) => fixture.cache
        .forAccount(account)
        .getSingleFile(url, key: plankaImageCacheKey(account, url));

    await fetch('https://planka.example/attachments/10/cover.png');
    final afterFirst = fixture.checks.length;
    expect(afterFirst, greaterThan(0));

    for (var i = 11; i <= 13; i++) {
      await fetch('https://planka.example/attachments/$i/cover.png');
    }

    expect(fixture.checks.length, afterFirst);
  });

  test('a failed index check is run again by the next request', () async {
    if (!Platform.isLinux) return;
    const account = 'https://planka.example#readiness-failure';
    final fixture = await _indexReadinessFixture(account);
    Future<File> fetch(String url) => fixture.cache
        .forAccount(account)
        .getSingleFile(url, key: plankaImageCacheKey(account, url));
    File(fixture.index).writeAsStringSync('[]');
    await Process.run('chmod', ['644', fixture.index]);
    final realChmod = chmodProcess;
    var failing = true;
    addTearDown(() => chmodProcess = realChmod);
    chmodProcess = (executable, arguments) async {
      if (failing && arguments.contains(fixture.index)) {
        return ProcessResult(0, 1, '', 'chmod: Operation not permitted');
      }
      return realChmod(executable, arguments);
    };

    await expectLater(
      fetch('https://planka.example/attachments/20/cover.png'),
      throwsA(isA<CacheOperationException>()),
    );
    final afterFailure = fixture.checks.length;
    expect(afterFailure, greaterThan(0));

    failing = false;
    await fetch('https://planka.example/attachments/21/cover.png');

    expect(fixture.checks.length, greaterThan(afterFailure));
    expect(FileStat.statSync(fixture.index).mode & 0x1FF, 0x180);
  });

  test(
    'disposing an unused image manager retries a failed support migration',
    () async {
      if (!Platform.isLinux) return;
      final root = await createCacheTestRoot('media_dispose_absent_store');
      addTearDown(() => root.delete(recursive: true));
      final dataHome = Directory(p.join(root.path, 'shared-data'))
        ..createSync();
      final support = Directory(p.join(dataHome.path, 'app.planka.planka_app'))
        ..createSync();
      await Process.run('chmod', ['775', dataHome.path]);
      final home = Directory(p.join(root.path, 'home'))..createSync();
      final fallback = Directory(
        p.join(home.path, '.cache', 'app.planka.planka_app'),
      );
      final legacyBoard = File(
        p.join(support.path, 'envelope_cache', 'account-a', 'board.json'),
      )..createSync(recursive: true);
      legacyBoard.writeAsStringSync('legacy');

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
      var ownershipChecks = 0;
      cacheOwnershipProcess = (executable, arguments) async {
        if (executable == 'id') return ProcessResult(0, 0, '$uid\n', '');
        if (executable == 'stat') {
          ownershipChecks++;
          return ProcessResult(0, 1, '', 'stat denied');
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

      final location = await resolveCacheSupportLocation();
      await expectLater(
        location.prepare(),
        throwsA(isA<CachePermissionException>()),
      );
      final checksAfterFailure = ownershipChecks;
      expect(checksAfterFailure, greaterThan(0));

      final cache = AccountImageCacheManager(
        fileService: _RecordingFileService(),
      );
      cache.forAccount('https://planka.example#unused-manager');
      await cache.dispose();

      expect(ownershipChecks, greaterThan(checksAfterFailure));
    },
  );

  test('a close failure releases the index connection for a retry', () async {
    if (!Platform.isLinux) return;
    const account = 'https://planka.example#close-failure-release';
    final fixture = await _indexReadinessFixture(account);
    final repository = _CloseFailsOnceRepository(fixture.index);
    final realFactory = indexStoreFactory;
    addTearDown(() => indexStoreFactory = realFactory);
    indexStoreFactory = (_) => repository;
    final realChmod = chmodProcess;
    var denyWideIndex = true;
    addTearDown(() => chmodProcess = realChmod);
    chmodProcess = (executable, arguments) async {
      if (denyWideIndex && arguments.contains(fixture.index)) {
        final mode = FileStat.statSync(fixture.index).mode & 0x1FF;
        if (mode == 0x1A4) return ProcessResult(0, 1, '', 'chmod denied');
      }
      return realChmod(executable, arguments);
    };
    Future<File> fetch(int id) => fixture.cache
        .forAccount(account)
        .getSingleFile(
          'https://planka.example/attachments/$id/cover.png',
          key: plankaImageCacheKey(
            account,
            'https://planka.example/attachments/$id/cover.png',
          ),
        );

    await expectLater(fetch(22), throwsA(isA<CacheOperationException>()));
    expect(repository.opens, 1);
    expect(repository.closes, 1);

    denyWideIndex = false;
    await fetch(23);

    expect(repository.opens, greaterThan(1));
    expect(FileStat.statSync(fixture.index).mode & 0x1FF, 0x180);
    await fixture.cache.forAccount(account).dispose();
  });

  test('reopening the index after a close checks it again', () async {
    if (!Platform.isLinux) return;
    const account = 'https://planka.example#readiness-reopen';
    final fixture = await _indexReadinessFixture(account);
    Future<File> fetch(String url) => fixture.cache
        .forAccount(account)
        .getSingleFile(url, key: plankaImageCacheKey(account, url));
    await fetch('https://planka.example/attachments/30/cover.png');

    await fixture.cache.forAccount(account).dispose();
    final afterClose = fixture.checks.length;
    await fetch('https://planka.example/attachments/31/cover.png');

    expect(fixture.checks.length, greaterThan(afterClose));
  });

  test(
    'a purge deletes a widened index without needing chmod',
    () async {
      if (!Platform.isLinux) return;
      const account = 'https://planka.example#purge-index';
      const imageUrl = 'https://planka.example/attachments/40/cover.png';
      final fixture = await _indexReadinessFixture(account);
      final namespace = fixture.namespace;
      List<File> cachedFiles() => !namespace.existsSync()
          ? <File>[]
          : namespace
                .listSync(recursive: true)
                .whereType<File>()
                .where((entry) => !p.basename(entry.path).startsWith('.'))
                .toList();
      await fixture.cache
          .forAccount(account)
          .getSingleFile(imageUrl, key: plankaImageCacheKey(account, imageUrl));
      final cached = cachedFiles();
      expect(cached, hasLength(1));
      // Removal can unlink the owned index even if chmod is unavailable.
      await Process.run('chmod', ['644', fixture.index]);
      final realChmod = chmodProcess;
      addTearDown(() => chmodProcess = realChmod);
      var refusedIndexChmod = false;
      chmodProcess = (executable, arguments) async {
        if (arguments.contains(fixture.index)) {
          refusedIndexChmod = true;
          return ProcessResult(0, 1, '', 'chmod: Operation not permitted');
        }
        return realChmod(executable, arguments);
      };

      await fixture.cache.purgeAccount(account);
      expect(refusedIndexChmod, isFalse);
      expect(File(fixture.index).existsSync(), isFalse);
      expect(cachedFiles(), isEmpty);
    },
  );

  test(
    'concurrent first writes to one cache key preserve the first writer bytes',
    () async {
      if (!Platform.isLinux) return;
      const account = 'https://planka.example#concurrent-first-write';
      const imageUrl = 'https://planka.example/attachments/concurrent.png';
      final fixture = await _indexReadinessFixture(account);
      final handle = fixture.cache.forAccount(account);
      final key = plankaImageCacheKey(account, imageUrl);
      await handle.putFile(
        imageUrl,
        Uint8List.fromList('seed'.codeUnits),
        key: key,
      );
      final file = (await handle.getFileFromCache(
        key,
        ignoreMemCache: true,
      ))!.file;
      await file.delete();
      _forceModeAtPermissionCheck(
        (path) =>
            p.isWithin(fixture.namespace.path, path) &&
            !p.basename(path).startsWith('.') &&
            FileSystemEntity.typeSync(path, followLinks: false) ==
                FileSystemEntityType.file,
        '0644',
      );
      final chmodStarted = Completer<void>();
      final releaseChmod = Completer<void>();
      final realChmod = chmodProcess;
      addTearDown(() => chmodProcess = realChmod);
      var heldFirstChmod = false;
      chmodProcess = (executable, arguments) async {
        final target = arguments.last;
        final isCacheFile =
            p.isWithin(fixture.namespace.path, target) &&
            !p.basename(target).startsWith('.') &&
            FileSystemEntity.typeSync(target) == FileSystemEntityType.file;
        if (isCacheFile && !heldFirstChmod) {
          heldFirstChmod = true;
          chmodStarted.complete();
          await releaseChmod.future;
        }
        return realChmod(executable, arguments);
      };

      final firstWriter = file.openWrite(mode: FileMode.append);
      await chmodStarted.future.timeout(const Duration(seconds: 5));
      final populatedWriter = file.openWrite(mode: FileMode.append);
      populatedWriter.write('first');
      await populatedWriter.flush().timeout(const Duration(seconds: 5));
      await populatedWriter.close().timeout(const Duration(seconds: 5));
      releaseChmod.complete();
      await firstWriter.close().timeout(const Duration(seconds: 5));

      expect(await File(file.path).readAsString(), 'first');
    },
  );

  test('a file whose owner-only setup fails never receives bytes', () async {
    if (!Platform.isLinux) return;
    const account = 'https://planka.example#write-setup';
    const imageUrl = 'https://planka.example/attachments/41/cover.png';
    final fixture = await _indexReadinessFixture(account);
    final namespace = fixture.namespace;
    const seedUrl = 'https://planka.example/attachments/41/seed.png';
    final seedFile = await fixture.cache
        .forAccount(account)
        .getSingleFile(seedUrl, key: plankaImageCacheKey(account, seedUrl));
    final preserved = File(p.join(namespace.path, 'preserved.bin'))
      ..writeAsStringSync('keep');
    final messages = <String>[];
    final previousDebugPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) messages.add(message);
    };
    addTearDown(() => debugPrint = previousDebugPrint);
    _forceModeAtPermissionCheck(
      (path) =>
          p.isWithin(namespace.path, path) &&
          !p.basename(path).startsWith('.') &&
          FileSystemEntity.typeSync(path, followLinks: false) ==
              FileSystemEntityType.file,
      '0644',
    );
    final realChmod = chmodProcess;
    addTearDown(() => chmodProcess = realChmod);
    String? failedPath;
    chmodProcess = (executable, arguments) async {
      final target = arguments.last;
      final isCacheFile =
          p.isWithin(namespace.path, target) &&
          !p.basename(target).startsWith('.') &&
          FileSystemEntity.typeSync(target) == FileSystemEntityType.file;
      if (isCacheFile) {
        failedPath ??= target;
        return ProcessResult(0, 1, '', 'chmod: Operation not permitted');
      }
      return realChmod(executable, arguments);
    };

    await expectLater(
      fixture.cache
          .forAccount(account)
          .getSingleFile(imageUrl, key: plankaImageCacheKey(account, imageUrl)),
      throwsA(isA<CacheOperationException>()),
    );

    expect(failedPath, isNotNull);
    expect(File(failedPath!).existsSync(), isFalse);
    expect(await seedFile.readAsString(), 'media');
    expect(await preserved.readAsString(), 'keep');
    expect(
      messages.where(
        (message) => message.startsWith('cache file permissions not set'),
      ),
      hasLength(1),
    );
    expect(
      messages.where(
        (message) =>
            message.startsWith('cache delegate reported a failed write'),
      ),
      isEmpty,
    );
  });

  test(
    'an image create failure is surfaced when cleanup finds a non-empty file',
    () async {
      if (!(Platform.isLinux || Platform.isMacOS)) return;
      const account = 'https://planka.example#owner-only-create-failure';
      const imageUrl = 'https://planka.example/attachments/43/cover.png';
      final fixture = await _indexReadinessFixture(account);
      final namespace = fixture.namespace;
      const seedUrl = 'https://planka.example/attachments/43/seed.png';
      await fixture.cache
          .forAccount(account)
          .getSingleFile(seedUrl, key: plankaImageCacheKey(account, seedUrl));

      final messages = <String>[];
      final previousDebugPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) messages.add(message);
      };
      addTearDown(() => debugPrint = previousDebugPrint);

      final realSyscalls = cacheFileSyscallOverridesForTesting;
      addTearDown(
        () => cacheFileSyscallOverridesForTesting = realSyscalls,
      );
      final failures = ReceivePort();
      addTearDown(failures.close);
      final port = failures.sendPort;
      final namespacePath = namespace.path;
      int? failedDescriptor;
      cacheFileSyscallOverridesForTesting = CacheFileSyscallOverrides(
        open: (path, flags, mode) {
          final descriptor = realSyscalls.open(path, flags, mode);
          if (descriptor >= 0 &&
              p.isWithin(namespacePath, path) &&
              !p.basename(path).startsWith('.')) {
            port.send(path);
            failedDescriptor = descriptor;
            File(path).writeAsStringSync('pre-written cache bytes');
            Process.runSync('chmod', ['644', path]);
          }
          return descriptor;
        },
        fchmod: (descriptor, mode) => descriptor == failedDescriptor
            ? -1
            : realSyscalls.fchmod(descriptor, mode),
        close: realSyscalls.close,
        errno: () => 13,
      );

      await expectLater(
        fixture.cache
            .forAccount(account)
            .putFile(
              imageUrl,
              Uint8List.fromList('image bytes'.codeUnits),
              key: plankaImageCacheKey(account, imageUrl),
            ),
        throwsA(isA<CacheOperationException>()),
      );

      final failedPath = await failures.first as String;
      expect(File(failedPath).readAsStringSync(), 'pre-written cache bytes');
      expect(
        messages.any(
          (message) => message.startsWith(
            'new owner-only cache file cleanup skipped because it is non-empty',
          ),
        ),
        isTrue,
      );
    },
  );

  test(
    'an index whose namespace was purged reads as a miss, then refetches once',
    () async {
      final root = await createCacheTestRoot('media_purged_index');
      addTearDown(() => root.delete(recursive: true));
      const account = 'https://planka.example#purged-index';
      const imageUrl = 'https://planka.example/attachments/90/cover.png';
      final key = plankaImageCacheKey(account, imageUrl);
      final namespace = Directory(
        p.join(
          root.path,
          'planka-images-${sha256.convert(utf8.encode(account))}',
        ),
      );
      final first = AccountImageCacheManager(
        cacheLocation: _cacheLocationFor(root),
        createRepository: _cacheRepositoryAt(root),
        fileService: _RecordingFileService(),
      );
      await first.forAccount(account).getSingleFile(imageUrl, key: key);
      await first.dispose();
      // The namespace was purged, but the index a previous launch left behind
      // still lists its entry.
      namespace.deleteSync(recursive: true);

      final service = _RecordingFileService();
      final relaunched = AccountImageCacheManager(
        cacheLocation: _cacheLocationFor(root),
        createRepository: _cacheRepositoryAt(root),
        fileService: service,
      );
      addTearDown(relaunched.dispose);
      final recovered = await relaunched
          .forAccount(account)
          .getSingleFile(imageUrl, key: key);

      expect(await recovered.readAsString(), 'media');
      expect(service.requests, 1);
    },
  );

  test(
    'a download that finishes after its account was removed creates nothing',
    () async {
      if (!Platform.isLinux) return;
      final root = await createCacheTestRoot('media_closed_create');
      addTearDown(() => root.delete(recursive: true));
      const account = 'https://planka.example#closed-create';
      const imageUrl = 'https://planka.example/attachments/80/cover.png';
      final service = _DelayedFileService();
      final cache = AccountImageCacheManager(
        cacheLocation: _cacheLocationFor(root),
        createRepository: _cacheRepositoryAt(root),
        fileService: service,
        lifecycle: AccountCacheLifecycle(
          removalTimeout: const Duration(milliseconds: 20),
        ),
      );
      addTearDown(cache.dispose);
      final namespace = Directory(
        p.join(
          root.path,
          'planka-images-${sha256.convert(utf8.encode(account))}',
        ),
      );
      final download = cache
          .forAccount(account)
          .getSingleFile(imageUrl, key: plankaImageCacheKey(account, imageUrl))
          .then<Object?>((_) => null, onError: (Object error) => error);
      await service.started.future;
      await cache.purgeAccount(account).then((_) {}, onError: (_) {});
      // The admitted download held its lease, so purge could not finish, and
      // the namespace it prepared is still here. Remove it as a completed purge
      // would, then let the download finish.
      if (namespace.existsSync()) namespace.deleteSync(recursive: true);

      // A failing chmod must not matter either: nothing should be restricted.
      final realChmod = chmodProcess;
      addTearDown(() => chmodProcess = realChmod);
      chmodProcess = (executable, arguments) async =>
          ProcessResult(0, 1, '', 'chmod: Operation not permitted');
      service.release.complete();

      expect(await download, isA<AccountCacheClosedException>());
      expect(namespace.existsSync(), isFalse);
    },
  );

  test(
    'a download after its namespace was removed owns a new owner-only namespace',
    () async {
      if (!Platform.isLinux) return;
      const account = 'https://planka.example#recreated-namespace';
      const first = 'https://planka.example/attachments/60/cover.png';
      const second = 'https://planka.example/attachments/61/cover.png';
      final fixture = await _indexReadinessFixture(account);
      Future<File> fetch(String url) => fixture.cache
          .forAccount(account)
          .getSingleFile(url, key: plankaImageCacheKey(account, url));
      await fetch(first);
      fixture.namespace.deleteSync(recursive: true);

      await fetch(second);

      expect(FileStat.statSync(fixture.namespace.path).mode & 0x1FF, 0x1C0);
      final cached = fixture.namespace.listSync().whereType<File>().where(
        (entry) => !p.basename(entry.path).startsWith('.'),
      );
      expect(cached, hasLength(1));
      expect(FileStat.statSync(cached.single.path).mode & 0x1FF, 0x180);
    },
  );

  test(
    'an image cache under the shared temporary directory uses the private fallback',
    () async {
      if (!Platform.isLinux) return;
      const account = 'https://planka.example#shared-support';
      const imageUrl = 'https://planka.example/attachments/70/cover.png';
      final shared = Directory('/tmp/planka-shared-support-$pid');
      final fallbackRoot = await createCacheTestRoot('media_fallback');
      addTearDown(() => fallbackRoot.delete(recursive: true));
      final realFallback = cacheFallbackDirectory;
      addTearDown(() => cacheFallbackDirectory = realFallback);
      cacheFallbackDirectory = (appName) async =>
          Directory(p.join(fallbackRoot.path, appName));
      TestWidgetsFlutterBinding.ensureInitialized();
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        return switch (call.method) {
          'getApplicationSupportDirectory' => shared.path,
          'getTemporaryDirectory' => shared.path,
          _ => null,
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final cache = AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(),
        fileService: _RecordingFileService(),
      );
      addTearDown(cache.dispose);

      final cached = await cache
          .forAccount(account)
          .getSingleFile(imageUrl, key: plankaImageCacheKey(account, imageUrl));

      final namespace = p.join(
        fallbackRoot.path,
        'app.planka.planka_app',
        'planka-images-${sha256.convert(utf8.encode(account))}',
      );
      expect(p.isWithin(fallbackRoot.path, cached.path), isTrue);
      expect(FileStat.statSync(namespace).mode & 0x1FF, 0x1C0);
      expect(FileStat.statSync(cached.path).mode & 0x1FF, 0x180);
      expect(shared.existsSync(), isFalse);
    },
  );

  test(
    'a failing cache base during file creation settles the image stream',
    () async {
      const account = 'https://planka.example#cache-base-failure';
      const imageUrl = 'https://planka.example/attachments/71/cover.png';
      final root = await createCacheTestRoot('media_base_failure');
      addTearDown(() => root.delete(recursive: true));
      final metadata = Directory(p.join(root.path, 'metadata'))
        ..createSync(recursive: true);
      var baseDirectoryCalls = 0;
      final cache = AccountImageCacheManager(
        cacheLocation: () async {
          baseDirectoryCalls++;
          throw StateError('cache base unavailable');
        },
        createRepository: (namespace) => JsonCacheInfoRepository.withFile(
          File(p.join(metadata.path, '$namespace.json')),
        ),
        fileService: _RecordingFileService(),
      );
      addTearDown(cache.dispose);
      final messages = <String>[];
      final realDebugPrint = debugPrint;
      addTearDown(() => debugPrint = realDebugPrint);
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) messages.add(message);
      };

      await expectLater(
        cache
            .forAccount(account)
            .getFileStream(imageUrl)
            .toList()
            .timeout(const Duration(seconds: 2)),
        throwsA(
          isA<CacheOperationException>().having(
            (error) => error.cause.errorType,
            'cause type',
            'StateError',
          ),
        ),
      );
      expect(baseDirectoryCalls, 1);
      expect(messages, contains(contains('cache getFileStream failed')));
    },
  );

  test('a denied queued image leaves the next download usable', () async {
    if (!Platform.isLinux) return;
    TestWidgetsFlutterBinding.ensureInitialized();
    final root = await createCacheTestRoot('media_queued_chmod');
    addTearDown(() => root.delete(recursive: true));
    _mockPathProvider(root, root);
    const account = 'https://planka.example#queued-chmod';
    const a = 'https://planka.example/media/a.png';
    const b = 'https://planka.example/media/b.png';
    const c = 'https://planka.example/media/c.png';
    final service = _SingleSlotFileService();
    final cache = AccountImageCacheManager(fileService: service);
    addTearDown(cache.dispose);
    final handle = cache.forAccount(account);
    final image = await handle.putFile(
      b,
      Uint8List.fromList('offline'.codeUnits),
    );
    await Process.run('chmod', ['644', image.path]);
    final chmod = chmodProcess;
    addTearDown(() => chmodProcess = chmod);
    chmodProcess = (executable, arguments) async {
      if (arguments.contains(image.path)) {
        return ProcessResult(0, 1, '', 'chmod denied');
      }
      return chmod(executable, arguments);
    };

    Future<Object> download(String url) => handle
        .downloadFile(url)
        .then<Object>((info) => info, onError: (Object error) => error);
    final first = download(a);
    await service.first.started.future.timeout(const Duration(seconds: 5));
    final denied = download(b);
    // Let each admission finish before freeing the only fetch slot.
    await handle.getFileFromMemory('barrier-b');
    final last = download(c);
    await handle.getFileFromMemory('barrier-c');
    final beforeRelease = service.urls.toList();
    service.first.release.complete();

    expect(await first, isA<FileInfo>());
    expect(await denied, isA<CacheOperationException>());
    expect(await last, isA<FileInfo>());
    expect(beforeRelease, [a]);
    expect(service.urls, [a, c]);
    expect(image.readAsStringSync(), 'offline');
  });

  test('a denied image chmod preserves the offline entry for retry', () async {
    if (!Platform.isLinux) return;
    const account = 'https://planka.example#retry-chmod';
    const url = 'https://planka.example/media/retry.png';
    final key = plankaImageCacheKey(account, url);
    final fixture = await _indexReadinessFixture(account);
    final handle = fixture.cache.forAccount(account);
    final image = await handle.putFile(
      url,
      Uint8List.fromList('offline'.codeUnits),
      key: key,
    );
    final chmod = chmodProcess;
    addTearDown(() => chmodProcess = chmod);
    await Process.run('chmod', ['644', image.path]);
    chmodProcess = (executable, arguments) async {
      if (arguments.contains(image.path)) {
        return ProcessResult(0, 1, '', 'chmod denied');
      }
      return chmod(executable, arguments);
    };
    await expectLater(
      handle
          .getFileFromCache(key, ignoreMemCache: true)
          .timeout(const Duration(seconds: 5)),
      throwsA(isA<CacheOperationException>()),
    );
    await expectLater(
      handle.getSingleFile(url, key: key),
      throwsA(isA<CacheOperationException>()),
    );
    chmodProcess = chmod;
    final retry = await handle.getFileFromCache(key, ignoreMemCache: true);
    expect(await retry?.file.readAsString(), 'offline');
    await fixture.cache.dispose();
    final cold = AccountImageCacheManager();
    addTearDown(cold.dispose);
    final restored = await cold.forAccount(account).getFileFromCache(key);
    expect(await restored?.file.readAsString(), 'offline');
    expect(FileStat.statSync(image.path).mode & 0x1FF, 0x180);
  });

  test('repeated denied downloads keep no descriptor or lease', () async {
    if (!Platform.isLinux) return;
    const account = 'https://planka.example#denied-downloads';
    final fixture = await _indexReadinessFixture(account);
    final namespace = fixture.namespace;
    _forceModeAtPermissionCheck(
      (path) =>
          p.isWithin(namespace.path, path) &&
          !p.basename(path).startsWith('.') &&
          FileSystemEntity.typeSync(path, followLinks: false) ==
              FileSystemEntityType.file,
      '0644',
    );
    final realChmod = chmodProcess;
    addTearDown(() => chmodProcess = realChmod);
    chmodProcess = (executable, arguments) async {
      final target = arguments.last;
      final isCacheFile =
          p.isWithin(namespace.path, target) &&
          !p.basename(target).startsWith('.') &&
          FileSystemEntity.typeSync(target) == FileSystemEntityType.file;
      if (isCacheFile) {
        return ProcessResult(0, 1, '', 'chmod: Operation not permitted');
      }
      return realChmod(executable, arguments);
    };
    Future<void> attempt(int i) => expectLater(
      fixture.cache
          .forAccount(account)
          .getSingleFile(
            'https://planka.example/attachments/$i/cover.png',
            key: plankaImageCacheKey(
              account,
              'https://planka.example/attachments/$i/cover.png',
            ),
          ),
      throwsA(isA<CacheOperationException>()),
    );
    int openDescriptors() =>
        Directory('/proc/self/fd').listSync(followLinks: false).length;

    await attempt(50);
    final before = openDescriptors();
    for (var i = 51; i <= 58; i++) {
      await attempt(i);
    }

    expect(openDescriptors() - before, lessThan(3));
    // A purge only completes once every admitted lease is released.
    await fixture.cache
        .purgeAccount(account)
        .timeout(const Duration(seconds: 10));
  });

  test('a putFile whose chmod is denied leaves no populated file', () async {
    if (!Platform.isLinux) return;
    const account = 'https://planka.example#put-denied';
    const imageUrl = 'https://planka.example/attachments/42/cover.png';
    final fixture = await _indexReadinessFixture(account);
    final namespace = fixture.namespace;
    _forceModeAtPermissionCheck(
      (path) =>
          p.isWithin(namespace.path, path) &&
          !p.basename(path).startsWith('.') &&
          FileSystemEntity.typeSync(path, followLinks: false) ==
              FileSystemEntityType.file,
      '0644',
    );
    final realChmod = chmodProcess;
    addTearDown(() => chmodProcess = realChmod);
    chmodProcess = (executable, arguments) async {
      final target = arguments.last;
      final isCacheFile =
          p.isWithin(namespace.path, target) &&
          !p.basename(target).startsWith('.') &&
          FileSystemEntity.typeSync(target) == FileSystemEntityType.file;
      if (isCacheFile) {
        return ProcessResult(0, 1, '', 'chmod: Operation not permitted');
      }
      return realChmod(executable, arguments);
    };

    await expectLater(
      fixture.cache
          .forAccount(account)
          .putFile(
            imageUrl,
            Uint8List.fromList('media'.codeUnits),
            key: plankaImageCacheKey(account, imageUrl),
          ),
      throwsA(isA<CacheOperationException>()),
    );

    final written = !namespace.existsSync()
        ? <File>[]
        : namespace
              .listSync(recursive: true)
              .whereType<File>()
              .where((entry) => !p.basename(entry.path).startsWith('.'))
              .toList();
    expect(written.every((file) => file.lengthSync() == 0), isTrue);
  });

  test('an interrupted download leaves its partial file owner-only', () async {
      if (!(Platform.isLinux || Platform.isMacOS)) return;
      final root = await Directory.systemTemp.createTemp('media_partial');
      addTearDown(() => root.delete(recursive: true));
      final metadata = Directory(p.join(root.path, 'metadata'))..createSync();
      final cache = AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(),
        cacheLocation: _cacheLocationFor(root),
        createRepository: (namespace) => JsonCacheInfoRepository.withFile(
          File(p.join(metadata.path, '$namespace.json')),
        ),
        fileService: _InterruptedFileService(),
      );
      addTearDown(cache.dispose);
      const account = 'https://planka.example#interrupted';
      const imageUrl = 'https://planka.example/attachments/9/cover.png';
      final namespace = Directory(
      p.join(
        root.path,
        'planka-images-${sha256.convert(utf8.encode(account))}',
      ),
      );

      await expectLater(
        cache
            .forAccount(account)
            .getSingleFile(imageUrl, key: plankaImageCacheKey(account, imageUrl)),
        throwsA(isA<CacheOperationException>()),
      );

      final partials = namespace
          .listSync()
          .whereType<File>()
          .where((entry) => !p.basename(entry.path).startsWith('.'))
          .toList();
      expect(partials, hasLength(1));
      expect(partials.single.lengthSync(), greaterThan(0));
      expect(FileStat.statSync(partials.single.path).mode & 0x1FF, 0x180);
  });

  test(
    'a delegate open failure is logged when the owner sink settles',
    () async {
      const account = 'https://planka.example#delegate-open-failure';
      const imageUrl = 'https://planka.example/media/delegate-open.png';
      final root = await Directory.systemTemp.createTemp('media_delegate_open');
      addTearDown(() => root.delete(recursive: true));
      final phases = _FilesystemPhases();
      final fileSystem = _PhasedFileSystem(phases);
      final cache = AccountImageCacheManager(
        cacheLocation: _cacheLocationFor(root),
        createRepository: _cacheRepositoryAt(root, fileSystem: fileSystem),
        fileSystem: fileSystem,
        lifecycle: AccountCacheLifecycle(),
      );
      addTearDown(cache.dispose);
      final handle = cache.forAccount(account);
      final key = plankaImageCacheKey(account, imageUrl);
      await handle.putFile(
        imageUrl,
        Uint8List.fromList('cached'.codeUnits),
        key: key,
      );
      final messages = <String>[];
      final realDebugPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) messages.add(message);
      };
      addTearDown(() => debugPrint = realDebugPrint);
      fileSystem.armed = true;
      phases.failDelegateOpen = true;

      final cached = await handle.getFileFromCache(key, ignoreMemCache: true);
      final sink = cached!.file.openWrite();
      sink.write('replacement');
      await expectLater(sink.close(), throwsA(isA<FileSystemException>()));

      expect(
        messages.where(
          (message) =>
              message.startsWith('cache delegate reported a failed write'),
        ),
        isNotEmpty,
      );
    },
  );

  test(
    'production filesystem holds a pre-admitted write across removal',
    () async {
      const accountA = 'https://planka.example#filesystem-a';
      const accountB = 'https://planka.example#filesystem-b';
      const imageUrl = 'https://planka.example/media/filesystem.png';
      final root = await Directory.systemTemp.createTemp('media_filesystem');
      addTearDown(() => root.delete(recursive: true));
      final phases = _FilesystemPhases();
      final fileSystem = _PhasedFileSystem(phases);
      final cache = AccountImageCacheManager(
        cacheLocation: _cacheLocationFor(root),
        createRepository: _cacheRepositoryAt(root, fileSystem: fileSystem),
        fileSystem: fileSystem,
        lifecycle: AccountCacheLifecycle(
          removalTimeout: const Duration(milliseconds: 20),
        ),
      );
      addTearDown(cache.dispose);
      final handleA = cache.forAccount(accountA);
      final handleB = cache.forAccount(accountB);
      final keyA = plankaImageCacheKey(accountA, imageUrl);
      final keyB = plankaImageCacheKey(accountB, imageUrl);
      await handleA.putFile(
        imageUrl,
        Uint8List.fromList('A'.codeUnits),
        key: keyA,
      );
      await handleB.putFile(
        imageUrl,
        Uint8List.fromList('B'.codeUnits),
        key: keyB,
      );
      fileSystem.armed = true;

      final file = (await handleA.getFileFromCache(
        keyA,
        ignoreMemCache: true,
      ))!.file;
      final write = file.writeAsBytes('late'.codeUnits);
      await phases.write.started.future;
      final purge = cache.purgeAccount(accountA);

      await expectLater(purge, throwsA(isA<CachePurgeException>()));
      phases.write.release.complete();
      await expectLater(write, throwsA(isA<AccountCacheClosedException>()));

      await cache.purgeAccount(accountA);
      expect(
        await (await handleB.getFileFromCache(
          keyB,
          ignoreMemCache: true,
        ))!.file.readAsString(),
        'B',
      );

      await cache.dispose();
      final cold = AccountImageCacheManager(
        cacheLocation: _cacheLocationFor(root),
        createRepository: _cacheRepositoryAt(root),
      );
      addTearDown(cold.dispose);
      expect(
        await cold
            .forAccount(accountA)
            .getFileFromCache(keyA, ignoreMemCache: true),
        isNull,
      );
      expect(
        await (await cold
                .forAccount(accountB)
                .getFileFromCache(keyB, ignoreMemCache: true))!
            .file
            .readAsString(),
        'B',
      );
    },
  );

  test(
    'production filesystem holds a media sink through open stream flush close',
    () async {
      const accountA = 'https://planka.example#filesystem-sink-a';
      const accountB = 'https://planka.example#filesystem-sink-b';
      const imageUrl = 'https://planka.example/media/filesystem-sink.png';
      final root = await Directory.systemTemp.createTemp('media_sink_phases');
      addTearDown(() => root.delete(recursive: true));
      final phases = _FilesystemPhases();
      final fileSystem = _PhasedFileSystem(phases);
      final cache = AccountImageCacheManager(
        cacheLocation: _cacheLocationFor(root),
        createRepository: _cacheRepositoryAt(root, fileSystem: fileSystem),
        fileSystem: fileSystem,
        lifecycle: AccountCacheLifecycle(
          removalTimeout: const Duration(milliseconds: 20),
        ),
      );
      addTearDown(cache.dispose);
      final handleA = cache.forAccount(accountA);
      final handleB = cache.forAccount(accountB);
      final keyA = plankaImageCacheKey(accountA, imageUrl);
      final keyB = plankaImageCacheKey(accountB, imageUrl);
      await handleA.putFile(
        imageUrl,
        Uint8List.fromList('A'.codeUnits),
        key: keyA,
      );
      await handleB.putFile(
        imageUrl,
        Uint8List.fromList('B'.codeUnits),
        key: keyB,
      );
      fileSystem.armed = true;

      final file = (await handleA.getFileFromCache(
        keyA,
        ignoreMemCache: true,
      ))!.file;
      final sink = file.openWrite();
      final streaming = sink.addStream(
        Stream<List<int>>.value('late'.codeUnits),
      );
      await phases.open.started.future.timeout(const Duration(seconds: 1));

      final purge = cache.purgeAccount(accountA);
      await expectLater(purge, throwsA(isA<CachePurgeException>()));

      phases.open.release.complete();
      await phases.stream.started.future.timeout(const Duration(seconds: 1));
      phases.stream.release.complete();
      await phases.flush.started.future.timeout(const Duration(seconds: 1));
      phases.flush.release.complete();
      await expectLater(streaming, throwsA(isA<AccountCacheClosedException>()));

      await phases.close.started.future.timeout(const Duration(seconds: 1));
      phases.close.release.complete();
      await phases.closeFinished.future.timeout(const Duration(seconds: 1));
      await cache.purgeAccount(accountA);

      expect(
        await (await handleB.getFileFromCache(
          keyB,
          ignoreMemCache: true,
        ))!.file.readAsString(),
        'B',
      );
      await cache.dispose();
      final cold = AccountImageCacheManager(
        cacheLocation: _cacheLocationFor(root),
        createRepository: _cacheRepositoryAt(root),
      );
      addTearDown(cold.dispose);
      expect(
        await cold
            .forAccount(accountA)
            .getFileFromCache(keyA, ignoreMemCache: true),
        isNull,
      );
      expect(
        await (await cold
                .forAccount(accountB)
                .getFileFromCache(keyB, ignoreMemCache: true))!
            .file
            .readAsString(),
        'B',
      );
    },
  );

  test(
    'removal bounds a never-ending media response without false success',
    () async {
      const account = 'https://planka.example#never-ending';
      final source = StreamController<FileResponse>();
      final backend = _ControlledMediaCache(responseStream: source.stream);
      final cache = AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(
          removalTimeout: const Duration(milliseconds: 20),
        ),
        createManager: (_) => backend,
      );
      final handle = cache.forAccount(account);
      final subscription = handle
          .getFileStream('https://planka.example/media/hanging.png')
          .listen((_) {});
      addTearDown(() async {
        await subscription.cancel();
        await source.close();
      });

      final removal = cache.purgeAccount(account);
      await expectLater(
        removal.timeout(const Duration(milliseconds: 250)),
        throwsA(isA<CachePurgeException>()),
      );

      await source.close();
      await cache.purgeAccount(account);
    },
  );

  test(
    'an admitted but never-listened stream does not block removal',
    () async {
      const account = 'https://planka.example#unlistened-stream';
      final backend = _ControlledMediaCache();
      final cache = AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(
          removalTimeout: const Duration(milliseconds: 20),
        ),
        createManager: (_) => backend,
      );
      final handle = cache.forAccount(account);

      // Admission happens when the handle creates the stream. No consumer
      // attaches, so there is no source subscription to cancel or drain.
      handle.getFileStream('https://planka.example/media/unlistened.png');

      await cache
          .purgeAccount(account)
          .timeout(const Duration(milliseconds: 250));
      expect(backend.emptyCalls, 1);
    },
  );

  test(
    'removal reports bounded media cancellation failure and can retry',
    () async {
      const account = 'https://planka.example#bounded-cancel';
      final source = StreamController<FileResponse>();
      final cache = AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(
          removalTimeout: const Duration(milliseconds: 20),
        ),
        createManager: (_) =>
            _ControlledMediaCache(responseStream: source.stream),
      );
      final handle = cache.forAccount(account);
      final subscription = handle
          .getFileStream('https://planka.example/media/bounded.png')
          .listen((_) {}, onError: (_) {});
      addTearDown(() async {
        await source.close();
        await subscription.cancel();
      });

      await expectLater(
        cache.purgeAccount(account),
        throwsA(isA<CachePurgeException>()),
      );
      expect(
        () => cache.forAccount(account),
        throwsA(isA<AccountCacheClosedException>()),
      );

      await source.close();
      await cache.purgeAccount(account);
    },
  );

  test(
    'an immediate retry stays failed until media cancellation settles',
    () async {
      const account = 'https://planka.example#immediate-retry';
      final source = StreamController<FileResponse>();
      var lateCommit = false;
      final cache = AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(
          removalTimeout: const Duration(milliseconds: 20),
        ),
        createManager: (_) =>
            _ControlledMediaCache(responseStream: source.stream),
      );
      final handle = cache.forAccount(account);
      final subscription = handle
          .getFileStream('https://planka.example/media/late-commit.png')
          .listen((_) {}, onError: (_) {});
      addTearDown(() async {
        await source.close();
        await subscription.cancel();
        await cache.dispose();
      });

      await expectLater(
        cache.purgeAccount(account),
        throwsA(isA<CachePurgeException>()),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await expectLater(
        cache.purgeAccount(account),
        throwsA(isA<CachePurgeException>()),
      );
      expect(lateCommit, isFalse);

      await source.close();
      lateCommit = true;
      expect(lateCommit, isTrue);
      await cache.purgeAccount(account);
    },
  );

  test(
    'a media cancellation error stays unresolved until the source settles',
    () async {
      const account = 'https://planka.example#cancel-error';
      final source = StreamController<FileResponse>();
      final listened = Completer<void>();
      source.onListen = listened.complete;
      final cache = AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(
          removalTimeout: const Duration(milliseconds: 20),
        ),
        createManager: (_) =>
            _ControlledMediaCache(responseStream: source.stream),
      );
      final handle = cache.forAccount(account);
      final subscription = handle
          .getFileStream('https://planka.example/media/cancel-error.png')
          .listen((_) {}, onError: (_) {});
      addTearDown(() async {
        await source.close();
        await subscription.cancel();
        await cache.dispose();
      });

      await listened.future;
      await expectLater(
        cache.purgeAccount(account),
        throwsA(isA<CachePurgeException>()),
      );
      await expectLater(
        cache.purgeAccount(account),
        throwsA(isA<CachePurgeException>()),
      );

      await source.close();
      await cache.purgeAccount(account);
    },
  );

  test(
    'concurrent media metadata failures stay with their owning stream',
    () async {
      const account = 'https://planka.example#metadata-owners';
      const imageA = 'https://planka.example/media/metadata-a.png';
      const imageB = 'https://planka.example/media/metadata-b.png';
      final root = await Directory.systemTemp.createTemp(
        'media_metadata_owners',
      );
      addTearDown(() => root.delete(recursive: true));
      final metadata = Directory(p.join(root.path, 'metadata'));
      await metadata.create(recursive: true);
      final failure = _RepositoryFailure();
      final keyA = plankaImageCacheKey(account, imageA);
      final keyB = plankaImageCacheKey(account, imageB);
      final gateA = Completer<void>();
      final startedA = Completer<void>();
      failure
        ..updateGates[keyA] = gateA
        ..updateStartedByKey[keyA] = startedA
        ..failKeys.add(keyA);
      CacheInfoRepository createRepository(String namespace) =>
          _FailingCacheInfoRepository(
            JsonCacheInfoRepository.withFile(
              File(p.join(metadata.path, '$namespace.json')),
            ),
            failure,
          );
      final cache = AccountImageCacheManager(
        cacheLocation: _cacheLocationFor(root),
        createRepository: createRepository,
        fileService: _RecordingFileService(),
      );
      addTearDown(cache.dispose);
      final handle = cache.forAccount(account);
      final firstValues = <FileResponse>[];
      final firstErrors = <Object>[];
      final firstDone = Completer<void>();
      final first = handle
          .getFileStream(imageA, key: keyA)
          .listen(
            firstValues.add,
            onError: (Object error, StackTrace _) => firstErrors.add(error),
            onDone: firstDone.complete,
          );
      addTearDown(first.cancel);
      await startedA.future;

      final secondValues = <FileResponse>[];
      final secondErrors = <Object>[];
      final secondDone = Completer<void>();
      final second = handle
          .getFileStream(imageB, key: keyB)
          .listen(
            secondValues.add,
            onError: (Object error, StackTrace _) => secondErrors.add(error),
            onDone: secondDone.complete,
          );
      addTearDown(second.cancel);

      await secondDone.future.timeout(const Duration(milliseconds: 250));
      expect(secondErrors, isEmpty);
      expect(secondValues.whereType<FileInfo>(), hasLength(1));

      gateA.complete();
      await firstDone.future;
      expect(firstErrors, hasLength(1));
      expect(firstErrors.single, isA<CacheOperationException>());
      expect(firstValues.whereType<FileInfo>(), isEmpty);
    },
  );

  test(
    'an unowned metadata failure is logged once and does not poison later purge',
    () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final root = await createCacheTestRoot('media_unowned_metadata');
      addTearDown(() => root.delete(recursive: true));
      final support = Directory(p.join(root.path, 'support'))..createSync();
      _mockPathProvider(support, root);

      final failure = _RepositoryFailure();
      final delegate = _FailingCacheInfoRepository(
        JsonCacheInfoRepository.withFile(
          File(p.join(support.path, 'index.json')),
        ),
        failure,
      );
      final tracked = trackCacheInfoRepositoryForTesting(delegate);
      BaseCacheManager createManager(String _) =>
          CacheManager(Config('unowned_metadata', repo: tracked));
      final cache = AccountImageCacheManager(createManager: createManager);
      addTearDown(cache.dispose);
      const account = 'https://planka.example#unowned-metadata';

      final messages = <String>[];
      final previousDebugPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) messages.add(message);
      };
      addTearDown(() => debugPrint = previousDebugPrint);

      failure.failNextUpdate = true;
      await tracked.updateOrInsert(
        CacheObject(
          'https://planka.example/media/unowned.png',
          key: 'unowned-key',
          relativePath: 'unowned-key.file',
          validTill: DateTime.now().add(const Duration(days: 1)),
        ),
      );

      expect(
        messages.where(
          (message) => message.startsWith('cache metadata write failed'),
        ),
        hasLength(1),
      );
      await expectLater(
        cache.purgeAccount(account),
        throwsA(isA<CachePurgeException>()),
      );
      await cache.purgeAccount(account);
    },
  );

  for (final statusCode in [HttpStatus.notModified, HttpStatus.notFound]) {
    test(
      '$statusCode response without a body does not retain an account lease',
      () async {
        final directory = await Directory.systemTemp.createTemp('media_status');
        addTearDown(() => directory.delete(recursive: true));
        final cache = AccountImageCacheManager(
          cacheLocation: _cacheLocationFor(directory),
          createRepository: _cacheRepositoryAt(directory),
          lifecycle: AccountCacheLifecycle(
            removalTimeout: const Duration(milliseconds: 20),
          ),
          fileService: _StatusFileService(statusCode),
        );
        addTearDown(cache.dispose);
        final handle = cache.forAccount(accountA);
        final request = handle.getSingleFile(
          'https://planka.example/media/status-$statusCode.png',
        );
        if (statusCode == HttpStatus.notFound) {
          await expectLater(request, throwsA(isA<CacheOperationException>()));
        } else {
          await request;
        }

        await cache.purgeAccount(accountA);
      },
    );
  }

  test('production media storage purge finds an unindexed orphan', () async {
    const account = 'https://production.example#orphan-canary';
    final namespace = 'planka-images-${sha256.convert(utf8.encode(account))}';
    final directory = Directory(p.join(productionRoot.path, namespace));
    final orphan = File(p.join(directory.path, 'orphan.file'));
    await orphan.create(recursive: true);
    await orphan.writeAsString('orphan');
    await Directory(
      p.join(productionRoot.path, 'metadata'),
    ).create(recursive: true);
    addTearDown(() => directory.delete(recursive: true));
    CacheInfoRepository createRepository(String namespace) =>
        JsonCacheInfoRepository.withFile(
          File(p.join(productionRoot.path, 'metadata', '$namespace.json')),
        );

    final cache = AccountImageCacheManager(
      cacheLocation: _cacheLocationFor(productionRoot),
      createRepository: createRepository,
    );
    await cache.purgeAccount(account);
    expect(await orphan.exists(), isFalse);

    final cold = AccountImageCacheManager(
      cacheLocation: _cacheLocationFor(productionRoot),
      createRepository: createRepository,
    );
    final handle = cold.forAccount(account);
    expect(
      await handle.getFileFromCache(
        plankaImageCacheKey(account, 'https://production.example/media/orphan'),
        ignoreMemCache: true,
      ),
      isNull,
    );
    await cold.dispose();
  });

  test(
    'production media storage retries after a metadata failure and removes the orphan',
    () async {
      const account = 'https://production.example#metadata-failure';
      const imageUrl = 'https://production.example/media/orphan.png';
      final root = await Directory.systemTemp.createTemp('media_metadata');
      addTearDown(() => root.delete(recursive: true));
      final metadata = Directory(p.join(root.path, 'metadata'));
      await metadata.create(recursive: true);
      final failure = _RepositoryFailure()..failNextUpdate = true;
      CacheInfoRepository createRepository(String namespace) =>
          _FailingCacheInfoRepository(
            JsonCacheInfoRepository.withFile(
              File(p.join(metadata.path, '$namespace.json')),
            ),
            failure,
          );
      final cache = AccountImageCacheManager(
        cacheLocation: _cacheLocationFor(root),
        createRepository: createRepository,
      );
      final handle = cache.forAccount(account);
      final key = plankaImageCacheKey(account, imageUrl);

      await expectLater(
        handle.putFile(
          imageUrl,
          Uint8List.fromList('orphan'.codeUnits),
          key: key,
        ),
        throwsA(isA<CacheOperationException>()),
      );
      final namespace = 'planka-images-${sha256.convert(utf8.encode(account))}';
      final files = Directory(p.join(root.path, namespace))
          .list(recursive: true, followLinks: false)
          .where((entry) => entry is File);
      expect(await files.toList(), isNotEmpty);

      await cache.purgeAccount(account);
      expect(Directory(p.join(root.path, namespace)).existsSync(), isFalse);

      await cache.purgeAccount(account);
      final cold = AccountImageCacheManager(
        cacheLocation: _cacheLocationFor(root),
        createRepository: createRepository,
      );
      expect(
        await cold
            .forAccount(account)
            .getFileFromCache(key, ignoreMemCache: true),
        isNull,
      );
      await cold.dispose();
    },
  );

  test(
    'metadata failure is a stream error and a later stream retry succeeds',
    () async {
      const account = 'https://production.example#stream-metadata-failure';
      const imageUrl =
          'https://production.example/media/stream-metadata-failure.png';
      final root = await Directory.systemTemp.createTemp(
        'media_stream_metadata',
      );
      addTearDown(() => root.delete(recursive: true));
      final metadata = Directory(p.join(root.path, 'metadata'));
      await metadata.create(recursive: true);
      final failure = _RepositoryFailure()..failNextUpdate = true;
      CacheInfoRepository createRepository(String namespace) =>
          _FailingCacheInfoRepository(
            JsonCacheInfoRepository.withFile(
              File(p.join(metadata.path, '$namespace.json')),
            ),
            failure,
          );
      final cache = AccountImageCacheManager(
        cacheLocation: _cacheLocationFor(root),
        createRepository: createRepository,
        fileService: _RecordingFileService(),
      );
      addTearDown(cache.dispose);
      final handle = cache.forAccount(account);
      final key = plankaImageCacheKey(account, imageUrl);
      final values = <FileResponse>[];
      final errors = <Object>[];
      final done = Completer<void>();

      final first = handle
          .getFileStream(imageUrl, key: key)
          .listen(
            values.add,
            onError: (Object error, StackTrace _) => errors.add(error),
            onDone: done.complete,
          );
      await done.future;
      await first.cancel();

      expect(errors, hasLength(1));
      expect(errors.single, isA<CacheOperationException>());
      expect(values.whereType<FileInfo>(), isEmpty);

      final retry = await handle.getFileStream(imageUrl, key: key).toList();
      expect(retry.whereType<FileInfo>(), hasLength(1));
      expect(
        await retry.whereType<FileInfo>().single.file.readAsString(),
        'media',
      );
    },
  );

  test(
    'delayed authenticated 304 metadata is drained before media removal',
    () async {
      const imageUrl = 'https://production.example/media/delayed-304.png';
      const token = 'delayed-304-token-canary';
      final keyA = plankaImageCacheKey(accountA, imageUrl);
      final keyB = plankaImageCacheKey(accountB, imageUrl);

      for (final releaseBeforeRemoval in [false, true]) {
        final root = await Directory.systemTemp.createTemp('media_delayed_304');
        final metadata = Directory(p.join(root.path, 'metadata'));
        await metadata.create(recursive: true);
        final failure = _RepositoryFailure();
        CacheInfoRepository createRepository(String namespace) =>
            _FailingCacheInfoRepository(
              JsonCacheInfoRepository.withFile(
                File(p.join(metadata.path, '$namespace.json')),
              ),
              failure,
            );
        final seed = AccountImageCacheManager(
          cacheLocation: _cacheLocationFor(root),
          createRepository: createRepository,
        );
        var seedDisposed = false;

        try {
          await seed
              .forAccount(accountA)
              .putFile(
                imageUrl,
                Uint8List.fromList('A'.codeUnits),
                key: keyA,
                maxAge: Duration.zero,
              );
          await seed
              .forAccount(accountB)
              .putFile(imageUrl, Uint8List.fromList('B'.codeUnits), key: keyB);
          await seed.dispose();
          seedDisposed = true;

          final metadataGate = Completer<void>();
          final metadataStarted = Completer<void>();
          final firstTouch = Completer<void>()..complete();
          failure.updateCounts.clear();
          failure.updateGatesByKey[keyA] = [firstTouch, metadataGate];
          failure.updateStartedByCall[keyA] = {2: metadataStarted};
          final service = _DelayedStatusFileService(HttpStatus.notModified);
          final cache = AccountImageCacheManager(
            lifecycle: AccountCacheLifecycle(
              removalTimeout: const Duration(milliseconds: 20),
            ),
            cacheLocation: _cacheLocationFor(root),
            createRepository: createRepository,
            fileService: service,
          );
          var disposed = false;
          final namespaceA =
              'planka-images-${sha256.convert(utf8.encode(accountA))}';

          Future<void> expectAStorageEmpty() async {
            final namespaceFiles = Directory(p.join(root.path, namespaceA));
            if (await namespaceFiles.exists()) {
              expect(
                await namespaceFiles
                    .list(recursive: true, followLinks: false)
                    .where((entry) => entry is File)
                    .toList(),
                isEmpty,
              );
            }
            final metadataFile = File(
              p.join(metadata.path, '$namespaceA.json'),
            );
            if (await metadataFile.exists()) {
              final repository = JsonCacheInfoRepository.withFile(metadataFile);
              await repository.open();
              try {
                expect(await repository.getAllObjects(), isEmpty);
              } finally {
                await repository.close();
              }
            }
          }

          try {
            final handleA = cache.forAccount(accountA, token: token);
            final delayed304 = handleA.getSingleFile(
              imageUrl,
              key: keyA,
              headers: {'Authorization': 'Bearer $token'},
            );
            final delayed304Outcome = delayed304.then<Object?>(
              (_) => null,
              onError: (Object error, StackTrace _) => error,
            );
            await service.started.future.timeout(
              const Duration(milliseconds: 250),
            );
            expect(service.url, imageUrl);
            expect(service.headers, {'Authorization': 'Bearer $token'});

            Future<void> expectRemovalFailure(Future<void> removal) async {
              await expectLater(removal, throwsA(isA<CachePurgeException>()));
            }

            if (releaseBeforeRemoval) {
              service.release.complete();
              await metadataStarted.future.timeout(
                const Duration(milliseconds: 250),
              );
              final removal = cache.purgeAccount(accountA);
              await expectRemovalFailure(removal);
            } else {
              var removalCompleted = false;
              final removal = cache
                  .purgeAccount(accountA)
                  .whenComplete(() => removalCompleted = true);
              await Future<void>.delayed(Duration.zero);
              expect(removalCompleted, isFalse);
              service.release.complete();
              await removal;
            }

            metadataGate.complete();
            expect(await delayed304Outcome, isA<AccountCacheClosedException>());
            await Future<void>.delayed(const Duration(milliseconds: 50));
            if (!releaseBeforeRemoval) await expectAStorageEmpty();
            await cache.purgeAccount(accountA);

            await cache.dispose();
            disposed = true;
            await expectAStorageEmpty();
            final cold = AccountImageCacheManager(
              cacheLocation: _cacheLocationFor(root),
              createRepository: createRepository,
            );
            expect(
              await cold
                  .forAccount(accountA)
                  .getFileFromCache(keyA, ignoreMemCache: true),
              isNull,
            );
            expect(
              (await cold
                      .forAccount(accountB)
                      .getFileFromCache(keyB, ignoreMemCache: true))!
                  .file
                  .readAsString(),
              completion('B'),
            );
            await cold.dispose();
          } finally {
            if (!disposed) await cache.dispose();
          }
        } finally {
          if (!seedDisposed) await seed.dispose();
          await root.delete(recursive: true);
        }
      }
    },
  );

  test(
    'a real media metadata commit crossing removal cannot survive cold reconstruction',
    () async {
      const imageUrl = 'https://planka.example/media/race.png';
      final root = await Directory.systemTemp.createTemp('media_commit_race');
      addTearDown(() => root.delete(recursive: true));
      final metadata = Directory(p.join(root.path, 'metadata'));
      await metadata.create(recursive: true);
      final failure = _RepositoryFailure();
      CacheInfoRepository createRepository(String namespace) =>
          _FailingCacheInfoRepository(
            JsonCacheInfoRepository.withFile(
              File(p.join(metadata.path, '$namespace.json')),
            ),
            failure,
          );
      final lifecycle = AccountCacheLifecycle();
      final cache = AccountImageCacheManager(
        lifecycle: lifecycle,
        cacheLocation: _cacheLocationFor(root),
        createRepository: createRepository,
      );
      addTearDown(cache.dispose);
      const keyA = 'race-key-a';
      const keyB = 'race-key-b';
      final handleB = cache.forAccount(accountB);
      await handleB.putFile(
        imageUrl,
        Uint8List.fromList('B'.codeUnits),
        key: keyB,
      );

      final handleA = cache.forAccount(accountA);
      final gate = Completer<void>();
      final started = Completer<void>();
      failure
        ..updateGate = gate
        ..updateStarted = started;
      final pending = handleA.putFile(
        imageUrl,
        Uint8List.fromList('A'.codeUnits),
        key: keyA,
      );
      await started.future;

      final removal = cache.purgeAccount(accountA);
      expect(
        () => cache.forAccount(accountA),
        throwsA(isA<AccountCacheClosedException>()),
      );
      gate.complete();
      failure.updateGate = null;
      await expectLater(pending, throwsA(isA<AccountCacheClosedException>()));
      await removal;

      expect(
        (await handleB.getFileFromCache(
          keyB,
          ignoreMemCache: true,
        ))!.file.readAsString(),
        completion('B'),
      );
      await cache.dispose();
      final cold = AccountImageCacheManager(
        cacheLocation: _cacheLocationFor(root),
        createRepository: createRepository,
      );
      addTearDown(cold.dispose);
      expect(
        await cold
            .forAccount(accountA)
            .getFileFromCache(keyA, ignoreMemCache: true),
        isNull,
      );
      expect(
        (await cold
                .forAccount(accountB)
                .getFileFromCache(keyB, ignoreMemCache: true))!
            .file
            .readAsString(),
        completion('B'),
      );
    },
  );

  test(
    'a cleared namespace that cannot be restricted fails the download promptly, and a later purge succeeds',
    () async {
      if (!(Platform.isLinux || Platform.isMacOS)) return;
      TestWidgetsFlutterBinding.ensureInitialized();
      const account = 'https://planka.example#cleared-namespace';
      const imageUrl = 'https://planka.example/media/cleared.png';
      final root = await createCacheTestRoot('media_cleared_namespace');
      addTearDown(() => root.delete(recursive: true));
      final support = Directory(p.join(root.path, 'support'))..createSync();
      _mockPathProvider(support, root);
      final lifecycle = AccountCacheLifecycle();
      final cache = AccountImageCacheManager(
        lifecycle: lifecycle,
        cacheLocation: _cacheLocationFor(root),
        fileService: _RecordingFileService(),
      );
      addTearDown(cache.dispose);
      final handle = cache.forAccount(account);
      await handle
          .getSingleFile(imageUrl, key: plankaImageCacheKey(account, imageUrl))
          .timeout(const Duration(seconds: 10));

      // The OS clears the prepared namespace, and the next chmod fails.
      final namespace = p.join(
        root.path,
        'planka-images-${sha256.convert(utf8.encode(account))}',
      );
      Directory(namespace).deleteSync(recursive: true);
      _forceModeAtPermissionCheck((path) => path == namespace, '0755');
      final realChmod = chmodProcess;
      addTearDown(() => chmodProcess = realChmod);
      chmodProcess = (executable, arguments) async =>
          ProcessResult(0, 1, '', 'chmod: Operation not permitted');
      const retryUrl = 'https://planka.example/media/retry.png';

      await expectLater(
        handle
            .getSingleFile(
              retryUrl,
              key: plankaImageCacheKey(account, retryUrl),
            )
            .timeout(const Duration(seconds: 10)),
        throwsA(isNot(isA<TimeoutException>())),
      );

      chmodProcess = realChmod;
      await cache.purgeAccount(account).timeout(const Duration(seconds: 10));
      // A removed account stays closed until it is signed in again.
      lifecycle.completeRemoval(account);
      lifecycle.reopen(account);
      final file = await cache
          .forAccount(account)
          .getSingleFile(imageUrl, key: plankaImageCacheKey(account, imageUrl))
          .timeout(const Duration(seconds: 10));
      expect(file.readAsStringSync(), 'media');
    },
  );

  for (final platform in ['android', 'ios']) {
    test(
      'an existing unmarked $platform cache is used without writing a marker',
      () async {
        TestWidgetsFlutterBinding.ensureInitialized();
        final realPlatform = cachePlatformName;
        addTearDown(() => cachePlatformName = realPlatform);
        cachePlatformName = () => platform;
        const account = 'https://planka.example#mobile-unmarked';
        const imageUrl = 'https://planka.example/media/mobile.png';
        final root = await createCacheTestRoot('media_mobile_unmarked');
        addTearDown(() => root.delete(recursive: true));
        final namespace = p.join(
          root.path,
          'planka-images-${sha256.convert(utf8.encode(account))}',
        );
        // A directory where the marker belongs makes any marker write fail, the
        // way a full or read-only cache would. Reads must not depend on it.
        Directory(p.join(namespace, '.owner-only')).createSync(recursive: true);
        final cache = AccountImageCacheManager(
          lifecycle: AccountCacheLifecycle(),
          cacheLocation: _cacheLocationFor(root),
          createRepository: (name) => JsonCacheInfoRepository.withFile(
            File(p.join(root.path, '$name.json')),
          ),
          fileService: _RecordingFileService(),
        );
        addTearDown(cache.dispose);

        final file = await cache
            .forAccount(account)
            .getSingleFile(
              imageUrl,
              key: plankaImageCacheKey(account, imageUrl),
            )
            .timeout(const Duration(seconds: 10));

        expect(file.readAsStringSync(), 'media');
        expect(
          FileSystemEntity.typeSync(p.join(namespace, '.owner-only')),
          FileSystemEntityType.directory,
        );
      },
    );
  }

  test(
    'purging resolves the image namespace once, however many images are cached',
    () async {
    if (!(Platform.isLinux || Platform.isMacOS)) return;
    TestWidgetsFlutterBinding.ensureInitialized();
    const account = 'https://planka.example#resolve-once';

    Future<int> resolutionsForPurge(int images) async {
      final root = await createCacheTestRoot('media_resolve_once');
      addTearDown(() => root.delete(recursive: true));
      final support = Directory(p.join(root.path, 'support'))..createSync();
      _mockPathProvider(support, root);
      var resolutions = 0;
      final cache = AccountImageCacheManager(
        lifecycle: AccountCacheLifecycle(),
        cacheLocation: () async {
          resolutions++;
          return CacheSupportLocation.forTestOverride(root);
        },
        fileService: _RecordingFileService(),
      );
      addTearDown(cache.dispose);
      final handle = cache.forAccount(account);
      for (var i = 0; i < images; i++) {
        final url = 'https://planka.example/media/$i.png';
        await handle
            .getSingleFile(url, key: plankaImageCacheKey(account, url))
            .timeout(const Duration(seconds: 10));
      }
      resolutions = 0;
      await cache.purgeAccount(account).timeout(const Duration(seconds: 10));
      return resolutions;
    }

    expect(await resolutionsForPurge(20), await resolutionsForPurge(2));
    },
  );
}
