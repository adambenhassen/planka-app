import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:io' as io;

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:file/file.dart' as file;
import 'package:file/local.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:pool/pool.dart';

import '../cache_lifecycle.dart';
import '../cache_permissions.dart';
import '../cache_log.dart';
import '../cache_purge.dart';
import '../security_redaction.dart';
import 'envelope.dart';

class ApiException implements Exception {
  final int? statusCode;
  final String message;
  ApiException(this.statusCode, String message)
    : message = redactDiagnostic(message);

  @override
  String toString() => 'ApiException($statusCode): $message';
}

/// A fresh Planka server requires accepting its Terms of Service before it
/// will issue a token. [login] throws this instead of returning; the caller
/// confirms with the user, calls [PlankaApi.acceptTerms], then retries login.
class TermsRequiredException implements Exception {
  final String pendingToken;
  TermsRequiredException(this.pendingToken) {
    registerSecret(pendingToken);
  }

  @override
  String toString() => 'TermsRequiredException';
}

/// A server with two-factor authentication enabled rejects login with 403
/// {step: verify-totp, pendingToken}. [login] throws this instead of returning;
/// the caller collects a code and calls [PlankaApi.verifyTotp].
///
/// For the ten minutes it lives, the pending token converts into a full access
/// token on six digits, so it is worth what the password is worth: hold it in
/// memory for the length of the step, never persist it, and never render it —
/// hence the constant [toString], since `showApiError` prints '$error' for
/// anything it does not recognise.
class TotpRequiredException implements Exception {
  final String pendingToken;
  TotpRequiredException(this.pendingToken) {
    registerSecret(pendingToken);
  }

  @override
  String toString() => 'TotpRequiredException';
}

/// The server rejected the submitted code (403). The pending token is still
/// valid, so the caller stays on the code step and can try again.
class TotpCodeRejectedException implements Exception {
  @override
  String toString() => 'TotpCodeRejectedException';
}

/// The pending token was invalid, or its ten-minute window closed (401). The
/// caller must start again from credentials. This is *not* session expiry —
/// no session exists yet.
class TotpPendingTokenExpiredException implements Exception {
  @override
  String toString() => 'TotpPendingTokenExpiredException';
}

/// Planka serves attachment and cover images behind session-cookie auth rather
/// than the Bearer header the REST API uses. This helper is the single source
/// of truth for the download-auth scheme, and every consumer goes through it.
///
/// A null result means [imageUrl] is not on the configured server origin and
/// must not be loaded with credentials.
Map<String, String>? imageAuthHeaders(
  String token, {
  required String serverUrl,
  required String imageUrl,
}) {
  registerSecret(token);
  final server = Uri.tryParse(serverUrl);
  final image = Uri.tryParse(imageUrl);
  if (server == null || image == null || !_sameOrigin(server, image)) {
    return null;
  }
  return {'Cookie': 'accessToken=$token'};
}

bool _sameOrigin(Uri server, Uri image) {
  if (!server.hasScheme ||
      server.host.isEmpty ||
      !image.hasScheme ||
      image.host.isEmpty) {
    return false;
  }
  return server.scheme.toLowerCase() == image.scheme.toLowerCase() &&
      server.host.toLowerCase() == image.host.toLowerCase() &&
      _originPort(server) == _originPort(image);
}

int _originPort(Uri uri) {
  if (uri.hasPort) return uri.port;
  return switch (uri.scheme.toLowerCase()) {
    'http' => 80,
    'https' => 443,
    _ => -1,
  };
}

/// Cached media requests carry the session cookie in their headers. Disabling
/// redirects keeps a response from replaying that cookie to another origin.
class _NoRedirectClient extends http.BaseClient {
  _NoRedirectClient() : _client = http.Client();

  final http.Client _client;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    request.followRedirects = false;
    return _client.send(request);
  }

  @override
  void close() => _client.close();
}

final FileService plankaImageFileService = _RedactingFileService(
  HttpFileService(httpClient: _NoRedirectClient()),
);

// This is an in-process handoff from the account cache handle to its file
// service. It lets the cache manager retain a sanitized URL while the
// authenticated transport still receives the caller's complete URL.
const _originalMediaUrlHeader = 'x-planka-original-url';

/// Keeps the third-party cache manager from persisting credentials returned in
/// a URL, response body, ETag, or content-type-derived filename. The wrapped
/// service still receives the authenticated headers needed for the request.
class _RedactingFileService extends FileService {
  _RedactingFileService(this._delegate) {
    concurrentFetches = _delegate.concurrentFetches;
  }

  final FileService _delegate;

  @override
  Future<FileServiceResponse> get(
    String url, {
    Map<String, String>? headers,
  }) async {
    try {
      final response = await _delegate.get(url, headers: headers);
      return _RedactingFileServiceResponse(response);
    } catch (error, stackTrace) {
      throw CacheOperationException.withCause(
        CacheOperation.fileService,
        error,
        stackTrace,
      );
    }
  }
}

class _RedactingFileServiceResponse implements FileServiceResponse {
  _RedactingFileServiceResponse(this._delegate);

  final FileServiceResponse _delegate;

  @override
  Stream<List<int>> get content async* {
    try {
      yield* redactCacheStream(_delegate.content);
    } catch (error, stackTrace) {
      throw CacheOperationException.withCause(
        CacheOperation.fileService,
        error,
        stackTrace,
      );
    }
  }

  @override
  int? get contentLength => _delegate.contentLength;

  @override
  int get statusCode => _delegate.statusCode;

  @override
  DateTime get validTill => _delegate.validTill;

  @override
  String? get eTag => null;

  @override
  String get fileExtension => 'file';
}

/// Associates the cache-manager response body with the account lifecycle. The
/// cache manager package owns the subscription that writes the file, so the
/// account lease must cancel the response body directly when removal starts.
class _AccountFileService extends FileService {
  _AccountFileService(this._accountId, this._lifecycle, this._delegate)
    : _fetches = Pool(_delegate.concurrentFetches) {
    // WebHelper drains its queue in the completing download's zone. Let each
    // request reach this service in its own zone and enforce the limit here.
    concurrentFetches = 0x7fffffff;
  }

  final Pool _fetches;
  final String _accountId;
  final AccountCacheLifecycle _lifecycle;
  final FileService _delegate;

  @override
  Future<FileServiceResponse> get(
    String url, {
    Map<String, String>? headers,
  }) async {
    // Keep an unreadable cached image intact until permissions recover.
    final operation = _TrackedCacheOperation.current!;
    operation.checkFileAccess();
    operation.fetchSlot = await _fetches.request();
    if (!_lifecycle.isUsable(_accountId)) throw AccountCacheClosedException();
    final generation = _lifecycle.generationFor(_accountId);
    final requestHeaders = <String, String>{...?headers};
    final originalUrl = requestHeaders.remove(_originalMediaUrlHeader) ?? url;
    final response = await _delegate.get(originalUrl, headers: requestHeaders);
    return _AccountFileServiceResponse(
      response,
      _accountId,
      _lifecycle,
      generation,
    );
  }
}

class _AccountFileServiceResponse implements FileServiceResponse {
  _AccountFileServiceResponse(
    this._delegate,
    this._accountId,
    this._lifecycle,
    this._generation,
  );

  final FileServiceResponse _delegate;
  final String _accountId;
  final AccountCacheLifecycle _lifecycle;
  final int _generation;
  Stream<List<int>>? _content;

  @override
  Stream<List<int>> get content => _content ??= _createContent();

  Stream<List<int>> _createContent() {
    final controller = StreamController<List<int>>();
    StreamSubscription<List<int>>? subscription;
    AccountCacheLease? lease;
    final sourceSettled = Completer<void>();
    Future<void>? cancellation;
    var cancelled = false;
    var released = false;
    var settlementFailureReported = false;

    void release() {
      if (released) return;
      released = true;
      lease?.release();
    }

    void markSourceSettled() {
      if (!sourceSettled.isCompleted) sourceSettled.complete();
    }

    void reportSettlementFailure(Object error, StackTrace stackTrace) {
      if (settlementFailureReported) return;
      settlementFailureReported = true;
      logCacheFailure(
        'cache response source settlement failed during removal',
        error: error,
        stackTrace: stackTrace,
      );
      lease?.reportRemovalFailure();
    }

    Future<void> finishAfterSource() async {
      try {
        await sourceSettled.future;
      } catch (error, stackTrace) {
        reportSettlementFailure(error, stackTrace);
      }
      if (!controller.isClosed) unawaited(controller.close());
      release();
    }

    Future<void> cancelImplementation() async {
      cancelled = true;
      if (subscription == null) {
        if (!controller.isClosed) unawaited(controller.close());
        release();
        return;
      }
      try {
        await sourceSettled.future.timeout(_lifecycle.removalTimeout);
      } on TimeoutException {
        lease?.reportRemovalFailure();
        if (!controller.isClosed) unawaited(controller.close());
        unawaited(finishAfterSource());
        return;
      } catch (error, stackTrace) {
        reportSettlementFailure(error, stackTrace);
        if (!controller.isClosed) unawaited(controller.close());
        unawaited(finishAfterSource());
        return;
      }
      if (!controller.isClosed) unawaited(controller.close());
      release();
    }

    Future<void> cancelSource() => cancellation ??= cancelImplementation();

    controller.onListen = () {
      try {
        lease = _lifecycle.acquire(_accountId, generation: _generation);
      } catch (e, s) {
        controller.addError(e, s);
        unawaited(controller.close());
        return;
      }
      if (cancelled) {
        unawaited(controller.close());
        release();
        return;
      }
      final shared = redactCacheStream(_delegate.content).asBroadcastStream();
      subscription = shared.listen(
        (chunk) {
          if (!cancelled && !controller.isClosed) controller.add(chunk);
        },
        onError: (Object error, StackTrace stackTrace) {
          if (!controller.isClosed) controller.addError(error, stackTrace);
        },
        onDone: () async {
          markSourceSettled();
          await controller.close();
          release();
        },
      );
      // This passive listener preserves an independent source-completion
      // signal when the data subscription reports a cancellation error.
      shared.listen(
        (_) {},
        onError: (Object _, StackTrace _) {},
        onDone: markSourceSettled,
      );
      lease!.onRemoval(cancelSource);
    };
    controller.onCancel = cancelSource;
    return controller.stream;
  }

  @override
  int? get contentLength => _delegate.contentLength;

  @override
  int get statusCode => _delegate.statusCode;

  @override
  DateTime get validTill => _delegate.validTill;

  @override
  String? get eTag => _delegate.eTag;

  @override
  String get fileExtension => _delegate.fileExtension;
}

typedef AccountImageCacheFactory = BaseCacheManager Function(String accountId);
typedef AccountCacheRepositoryFactory =
    CacheInfoRepository Function(String namespace);
typedef AccountCacheLocationProvider = Future<CacheSupportLocation> Function();
typedef AccountImageCacheEvictor = FutureOr<void> Function(Object key);

/// Stable cache key for one authenticated media URL and one account.
///
/// Both parts are hashed so neither a URL query credential nor an account
/// identifier can become a raw cache identity or filesystem name.
String plankaImageCacheKey(String accountId, String imageUrl) =>
    'planka-image-${sha256.convert(utf8.encode('$accountId\u0000$imageUrl'))}';

String _plankaImageCacheNamespace(String accountId) =>
    'planka-images-${sha256.convert(utf8.encode(accountId))}';

Future<List<FileSystemEntity>> _indexPurgeSiblings(
  Directory directory,
  RegExp pattern,
) async {
  if (await FileSystemEntity.type(directory.path, followLinks: false) !=
      FileSystemEntityType.directory) {
    return const [];
  }
  final siblings = <FileSystemEntity>[];
  await for (final entry in directory.list(followLinks: false)) {
    if (pattern.hasMatch(p.basename(entry.path))) {
      siblings.add(entry);
    }
  }
  return siblings;
}

const _legacyOwnerOnlyMarker = '.owner-only';
const _cacheTreeSweepMarker = '.cache-permissions-sweep-v1';

final _legacyImageNamespace = RegExp(r'^planka-images-[0-9a-f]{64}$');
List<Directory> Function() legacyLinuxImageCacheRoots = () => [
  Directory('/tmp'),
  Directory('/var/tmp'),
];

/// Namespace preparations in flight. Failed setup is discarded so it can be
/// retried on the next access.
final Map<String, Future<_CacheNamespace>> _imageNamespacePreparations =
    {};

/// Removes one legacy entry. Tests replace it to make a removal fail, which
/// root or non-root users cannot do reliably with permissions alone.
Future<void> Function(FileSystemEntity entry) legacyEntryDelete =
    _deleteLegacyEntry;

Future<void> _deleteLegacyEntry(FileSystemEntity entry) async {
  await deleteOwnedLegacyCacheEntry(entry.path);
}

/// Deletes image caches that earlier Linux builds wrote under [temporary].
/// They are not migrated: the server is the source of truth, so images are
/// fetched again. Links are removed, never followed, because the temporary
/// directory is shared with other local users.
///
/// Every matching entry is attempted. Entries that still cannot be removed,
/// such as another user's leftovers, make the call throw so the caller can
/// report them; they are retried on the next launch.
Future<void> removeLegacyImageCache(
  Directory temporary, {
  CacheSupportLocation? activeSupport,
  Set<String>? failedTargets,
}) async {
  if (!await temporary.exists()) return;
  Object? firstFailure;
  StackTrace? firstFailureStack;
  await for (final entry in temporary.list(followLinks: false)) {
    if (!_legacyImageNamespace.hasMatch(p.basename(entry.path))) continue;
    if (activeSupport?.overlapsLegacyEntry(entry.path) ?? false) continue;
    try {
      await legacyEntryDelete(entry);
    } catch (e, s) {
      failedTargets?.add(entry.path);
      logCacheFailure(
        'legacy image cache entry not removed',
        error: e,
        stackTrace: s,
      );
      firstFailure ??= e;
      firstFailureStack ??= s;
    }
  }
  if (firstFailure != null) {
    throw CachePurgeException.withCause(
      CacheName.legacy,
      firstFailure,
      firstFailureStack ?? StackTrace.current,
    );
  }
}

/// Runs [removeLegacyImageCache] for the known shared roots and configured
/// temporary directory. Started without awaiting at startup so it does not
/// hold the first frame. A failure is logged here and retried on the next
/// launch.
Future<void> purgeLegacyLinuxImageCache() async {
  if (!Platform.isLinux) return;
  final sharedLocations = <String>[];
  try {
    sharedLocations.addAll(
      legacyLinuxImageCacheRoots().map((directory) => directory.path),
    );
  } catch (e, stackTrace) {
    _logLegacyImageCachePurgeFailure(e, stackTrace);
  }
  String? temporaryPath;
  try {
    final temporary = await getTemporaryDirectory();
    final resolvedTemporary = await resolveCacheLocationPath(temporary.path);
    if (!sharedLocations.any(
      (location) => p.equals(location, resolvedTemporary),
    )) {
      temporaryPath = resolvedTemporary;
    }
  } catch (e, stackTrace) {
    _logLegacyImageCachePurgeFailure(e, stackTrace);
  }
  CacheSupportLocation? activeSupport;
  try {
    activeSupport = await resolveCacheSupportLocation();
  } catch (e, stackTrace) {
    _logLegacyImageCachePurgeFailure(e, stackTrace);
  }
  for (final path in sharedLocations) {
    try {
      final resolved = await resolveCacheLocationPath(path);
      if (activeSupport != null && await activeSupport.matchesPath(resolved)) {
        continue;
      }
      await removeLegacyImageCache(
        Directory(resolved),
        activeSupport: activeSupport,
      );
    } catch (e, stackTrace) {
      _logLegacyImageCachePurgeFailure(e, stackTrace);
    }
  }
  // A custom temporary path may also be the active image cache base. If the
  // support lookup failed, its role is ambiguous, so leave it for a later
  // launch while still sweeping the known shared roots above.
  if (activeSupport == null) return;
  final failedTargets = <String>{};
  if (temporaryPath != null) {
    try {
      final resolved = await resolveCacheLocationPath(temporaryPath);
      if (!await activeSupport.matchesPath(resolved)) {
        await removeLegacyImageCache(
          Directory(resolved),
          activeSupport: activeSupport,
          failedTargets: failedTargets,
        );
      }
    } catch (e, stackTrace) {
      _logLegacyImageCachePurgeFailure(e, stackTrace);
    }
  }
  try {
    await retryLegacyImageDeletes(activeSupport, failedTargets);
  } catch (e, stackTrace) {
    _logLegacyImageCachePurgeFailure(e, stackTrace);
  }
}

void _logLegacyImageCachePurgeFailure(Object error, StackTrace stackTrace) {
  // The exception's toString omits its cause, so log the redacted cause.
  final cause = error is CachePurgeException ? error : null;
  logCacheFailure(
    'legacy image cache purge incomplete',
    error: cause?.cause ?? error,
    stackTrace: cause?.cause.stackTrace ?? stackTrace,
  );
}

/// Owns one persistent media cache namespace per account.
///
/// A manager is recreated from the same deterministic namespace after a
/// process restart, while [purgeAccount] only empties the requested account's
/// namespace.
class AccountImageCacheManager {
  AccountImageCacheManager({
    AccountImageCacheFactory? createManager,
    AccountCacheLifecycle? lifecycle,
    AccountCacheRepositoryFactory? createRepository,
    @visibleForTesting AccountCacheLocationProvider? cacheLocation,
    FileService? fileService,
    file.FileSystem? fileSystem,
    AccountImageCacheEvictor? evictImageKey,
  }) : _lifecycle = lifecycle ?? AccountCacheLifecycle(),
       _evictImageKey = evictImageKey ?? _evictFlutterImage,
       _usesDefaultCacheLayout =
           createManager == null &&
           cacheLocation == null &&
           createRepository == null &&
           fileSystem == null {
    _createManager =
        createManager ??
        ((accountId) => _createDefaultManager(
          accountId,
          cacheLocation,
          createRepository,
          fileService,
          fileSystem,
          _lifecycle,
        ));
  }

  late final AccountImageCacheFactory _createManager;
  final AccountCacheLifecycle _lifecycle;
  final AccountImageCacheEvictor _evictImageKey;
  final bool _usesDefaultCacheLayout;
  final Map<String, BaseCacheManager> _managers = {};
  final Map<String, _AccountCacheHandle> _handles = {};
  final Map<String, Set<Object>> _trackedImageKeys = {};
  final Set<String> _purgedImageAccounts = {};

  static Future<void> _evictFlutterImage(Object key) async {
    if (key case final ImageProvider<Object> provider) {
      await provider.evict();
      return;
    }
    PaintingBinding.instance.imageCache.evict(key);
  }

  /// Records the exact image-provider key created by a cached image widget.
  /// The provider object, rather than only its URL, is needed because Flutter's
  /// global image cache keys include the account cache manager and cache key.
  void trackImageKey(String accountId, Object key) {
    if (accountId.isEmpty) {
      throw ArgumentError.value(accountId, 'accountId');
    }
    if (_purgedImageAccounts.contains(accountId)) {
      unawaited(_evictLateImageKey(accountId, key));
      return;
    }
    _trackedImageKeys.putIfAbsent(accountId, () => <Object>{}).add(key);
  }

  Future<void> _evictLateImageKey(String accountId, Object key) async {
    try {
      await _evictImageKey(key);
    } catch (error) {
      _trackedImageKeys.putIfAbsent(accountId, () => <Object>{}).add(key);
      debugPrint('account image eviction failed: ${redactDiagnostic(error)}');
    }
  }

  Future<void> _evictTrackedImageKeys(String accountId) async {
    final keys = {...?_trackedImageKeys[accountId]};
    if (keys.isEmpty) return;
    final failed = <Object>{};
    Object? firstFailure;
    StackTrace? firstFailureStack;
    await Future.wait(
      keys.map((key) async {
        try {
          await _evictImageKey(key);
        } catch (error, stackTrace) {
          failed.add(key);
          firstFailure ??= error;
          firstFailureStack ??= stackTrace;
        }
      }),
    );
    // A late image builder can register another key while this pass is in
    // flight. Preserve that key, and only remove the snapshot entries that
    // were actually evicted by this pass.
    final remaining = {...?_trackedImageKeys[accountId]}
      ..removeAll(keys)
      ..addAll(failed);
    if (remaining.isEmpty) {
      _trackedImageKeys.remove(accountId);
    } else {
      _trackedImageKeys[accountId] = remaining;
    }
    if (firstFailure != null) {
      Error.throwWithStackTrace(firstFailure!, firstFailureStack!);
    }
  }

  /// Makes decoded images unavailable when an authenticated session leaves
  /// the foreground. Persistent files stay account-scoped for offline use,
  /// but Flutter's process-global decoded cache must not survive a logout or
  /// account switch. Late image builders for the inactive account are evicted
  /// as well until that account is selected again.
  Future<void> evictDecodedAccount(String accountId) async {
    if (accountId.isEmpty) {
      throw ArgumentError.value(accountId, 'accountId');
    }
    _purgedImageAccounts.add(accountId);
    try {
      await _evictTrackedImageKeys(accountId);
    } catch (error) {
      debugPrint('account image eviction failed: ${redactDiagnostic(error)}');
      rethrow;
    }
  }

  BaseCacheManager forAccount(String accountId, {String? token}) {
    if (accountId.isEmpty) {
      throw ArgumentError.value(accountId, 'accountId');
    }
    registerSecret(token);
    _lifecycle.register(accountId);
    _purgedImageAccounts.remove(accountId);
    final generation = _lifecycle.generationFor(accountId);
    final existing = _handles[accountId];
    if (existing != null && existing.generation == generation) return existing;
    final manager = _managers.putIfAbsent(
      accountId,
      () => _createManager(accountId),
    );
    final handle = _AccountCacheHandle(
      accountId,
      manager,
      _lifecycle,
      generation,
    );
    _handles[accountId] = handle;
    return handle;
  }

  /// Removes one account's media and verifies its on-disk namespace is empty.
  Future<void> purgeAccount(String accountId) async {
    if (accountId.isEmpty) {
      throw ArgumentError.value(accountId, 'accountId');
    }
    final purgeDefaultLinuxNamespace =
        _usesDefaultCacheLayout && cachePlatformName() == 'linux';
    final purgeDefaultMacOSIndex =
        _usesDefaultCacheLayout && cachePlatformName() == 'macos';
    _purgedImageAccounts.add(accountId);
    Object? firstFailure;
    StackTrace? firstFailureStack;
    final evictFuture = _evictTrackedImageKeys(accountId);
    try {
      await _lifecycle.beginRemoval(accountId);
    } catch (e, s) {
      firstFailure = e;
      firstFailureStack = s;
    }
    try {
      await evictFuture;
    } catch (e, s) {
      firstFailure ??= e;
      firstFailureStack ??= s;
    }
    if (firstFailure != null) {
      throw CachePurgeException.withCause(
        CacheName.media,
        firstFailure,
        firstFailureStack ?? StackTrace.current,
      );
    }
    var manager = _managers.remove(accountId);
    _handles.remove(accountId);
    try {
      // Opening a cold Linux index would migrate other accounts' caches.
      // The direct namespace purge below needs only the account id.
      if (purgeDefaultLinuxNamespace) {
        if (manager case CacheManager concrete) {
          final repository = concrete.config.repo;
          if (repository is _TrackedCacheInfoRepository) {
            repository.retireWrites();
          }
        }
      } else {
        manager ??= _createManager(accountId);
      }
    } catch (e, s) {
      throw CachePurgeException.withCause(CacheName.media, e, s);
    }

    await _waitForPending(manager, (e, s) {
      firstFailure ??= e;
      firstFailureStack ??= s;
    });
    // Linux namespaces and indexes are per-account. Remove those account-owned
    // paths directly instead of letting an unrelated rejected index entry
    // block removal after the namespace itself is gone.
    final targets = purgeDefaultLinuxNamespace || manager == null
        ? null
        : await _mediaFiles(manager, (e, s) {
            firstFailure ??= e;
            firstFailureStack ??= s;
          });
    if (manager case CacheManager concrete) {
      concrete.store.emptyMemoryCache();
    }
    if (targets != null) {
      await Future.wait(
        targets.map((target) async {
          try {
            if (await target.exists()) await target.delete();
          } catch (e, s) {
            firstFailure ??= e;
            firstFailureStack ??= s;
          }
        }),
      );
      for (final target in targets) {
        try {
          if (await target.exists()) {
            firstFailure ??= StateError('Media cache targets remain');
            firstFailureStack ??= StackTrace.current;
          }
        } catch (e, s) {
          firstFailure ??= e;
          firstFailureStack ??= s;
        }
      }
    }
    await _waitForPending(manager, (e, s) {
      firstFailure ??= e;
      firstFailureStack ??= s;
    });
    try {
      if (firstFailure == null &&
          !purgeDefaultLinuxNamespace &&
          manager != null) {
        await manager.emptyCache();
        await _waitForPending(manager, (e, s) {
          firstFailure ??= e;
          firstFailureStack ??= s;
        });
        await _verifyEmpty(manager);
      }
    } catch (e, s) {
      firstFailure ??= e;
      firstFailureStack ??= s;
    }

    try {
      await manager?.dispose();
    } catch (e, s) {
      firstFailure ??= e;
      firstFailureStack ??= s;
    }

    if (firstFailure == null && !purgeDefaultLinuxNamespace) {
      if (manager case CacheManager concrete) {
        try {
          final fileSystem = _rawFileSystem(concrete.config.fileSystem);
          if (fileSystem case _AccountDirectoryFileSystem accountFileSystem) {
            final namespace = await accountFileSystem.prepareExisting();
            if (namespace != null && await namespace.exists()) {
              await namespace.delete(recursive: true);
              forgetCacheTreePreparation(namespace.path);
              _imageNamespacePreparations.remove(namespace.path);
              accountFileSystem._clearPreparationAfterPurge();
            }
          }
        } catch (e, s) {
          firstFailure = e;
          firstFailureStack = s;
        }
      }
    }

    if (firstFailure == null &&
        !purgeDefaultLinuxNamespace &&
        !purgeDefaultMacOSIndex) {
      BaseCacheManager? reconstructed;
      try {
        reconstructed = _createManager(accountId);
        await _verifyEmpty(reconstructed);
      } catch (e, s) {
        firstFailure = e;
        firstFailureStack = s;
      } finally {
        try {
          await reconstructed?.dispose();
        } catch (e, s) {
          firstFailure ??= e;
          firstFailureStack ??= s;
        }
      }
    }

    Future<void> purgeMacOSIndexes() async {
      try {
        final namespace = _plankaImageCacheNamespace(accountId);
        final directories = await cacheSupportDirectoriesForPurge();
        for (final directory in directories) {
          var copies = const <FileSystemEntity>[];
          try {
            copies = await _indexPurgeSiblings(
              directory,
              sqliteIndexTemporaryPattern(namespace),
            );
          } catch (error, stackTrace) {
            logCacheFailure(
              'macOS image cache copies could not be listed at '
              '${redactDiagnostic(directory.path)}',
              error: error,
              stackTrace: stackTrace,
            );
            firstFailure ??= error;
            firstFailureStack ??= stackTrace;
          }
          for (final target in [
            for (final sidecar in ['', '-journal', '-wal', '-shm'])
              p.join(directory.path, '$namespace.db$sidecar'),
            for (final copy in copies) copy.path,
          ]) {
            try {
              await deleteOwnedLegacyCacheEntry(
                target,
                allowDirectory: false,
              );
              if (await FileSystemEntity.type(target, followLinks: false) !=
                  FileSystemEntityType.notFound) {
                throw FileSystemException(
                  'Media cache index target remains',
                  target,
                );
              }
            } catch (error, stackTrace) {
              logCacheFailure(
                'macOS image cache index not removed at '
                '${redactDiagnostic(target)}',
                error: error,
                stackTrace: stackTrace,
              );
              firstFailure ??= error;
              firstFailureStack ??= stackTrace;
            }
          }
        }
      } catch (error, stackTrace) {
        logCacheFailure(
          'macOS image cache index locations could not be resolved',
          error: error,
          stackTrace: stackTrace,
        );
        firstFailure ??= error;
        firstFailureStack ??= stackTrace;
      }
    }

    Future<void> purgeLinuxNamespace() async {
      try {
        final namespace = _plankaImageCacheNamespace(accountId);
        final locations = await cacheSupportPurgeLocations();
        for (final directory in locations.directories) {
          final namespacePath = p.join(directory.path, namespace);
          for (final target in [
            namespacePath,
            p.join(directory.path, '$namespace.json'),
          ]) {
            try {
              await deleteOwnedLegacyCacheEntry(
                target,
                allowDirectory: target == namespacePath,
              );
              if (await FileSystemEntity.type(target, followLinks: false) !=
                  FileSystemEntityType.notFound) {
                throw FileSystemException('Media cache target remains', target);
              }
              if (target == namespacePath) {
                forgetCacheTreePreparation(namespacePath);
                _imageNamespacePreparations.remove(namespacePath);
              }
            } catch (error, stackTrace) {
              logCacheFailure(
                'legacy image cache entry not removed at ${redactDiagnostic(target)}',
                error: error,
                stackTrace: stackTrace,
              );
              firstFailure ??= error;
              firstFailureStack ??= stackTrace;
            }
          }
          final List<FileSystemEntity> siblings;
          try {
            siblings = await _indexPurgeSiblings(
              directory,
              imageIndexSiblingPattern(namespace),
            );
          } catch (error, stackTrace) {
            logCacheFailure(
              'legacy image cache sibling files could not be listed '
              'at ${redactDiagnostic(directory.path)}',
              error: error,
              stackTrace: stackTrace,
            );
            firstFailure ??= error;
            firstFailureStack ??= stackTrace;
            continue;
          }
          for (final sibling in siblings) {
            try {
              await deleteOwnedLegacyCacheEntry(
                sibling.path,
                allowDirectory: false,
              );
              if (await FileSystemEntity.type(
                    sibling.path,
                    followLinks: false,
                  ) !=
                  FileSystemEntityType.notFound) {
                throw FileSystemException(
                  'Media cache sibling remains',
                  sibling.path,
                );
              }
            } catch (error, stackTrace) {
              logCacheFailure(
                'legacy image cache sibling not removed at '
                '${redactDiagnostic(sibling.path)}',
                error: error,
                stackTrace: stackTrace,
              );
              firstFailure ??= error;
              firstFailureStack ??= stackTrace;
            }
          }
        }
        if (firstFailure == null) await locations.retireEmptyMoves();
      } catch (error, stackTrace) {
        logCacheFailure(
          'legacy image cache locations could not be resolved',
          error: error,
          stackTrace: stackTrace,
        );
        firstFailure ??= error;
        firstFailureStack ??= stackTrace;
      }
    }

    // Drain the manager first. Its last open or save may need the same queue.
    if (firstFailure == null && purgeDefaultMacOSIndex) {
      await serializeCacheSupportMutation(
        'macos-media-purge',
        purgeMacOSIndexes,
      );
      // Both database paths were verified absent above. Opening another
      // manager would recreate the original SQLite file, so check the cold
      // namespace directly as well.
      try {
        final temporary = await getTemporaryDirectory();
        final path = p.join(
          temporary.path,
          _plankaImageCacheNamespace(accountId),
        );
        if (await FileSystemEntity.type(path, followLinks: false) !=
            FileSystemEntityType.notFound) {
          throw FileSystemException('Media cache namespace remains', path);
        }
      } catch (error, stackTrace) {
        firstFailure ??= error;
        firstFailureStack ??= stackTrace;
      }
    } else if (purgeDefaultLinuxNamespace) {
      await serializeCacheSupportMutation(
        'linux-media-purge',
        purgeLinuxNamespace,
      );
    }

    if (firstFailure != null) {
      throw CachePurgeException.withCause(
        CacheName.media,
        firstFailure!,
        firstFailureStack ?? StackTrace.current,
      );
    }
  }

  Future<void> dispose() async {
    final managers = _managers.values.toList();
    _managers.clear();
    _handles.clear();
    Object? firstFailure;
    StackTrace? firstFailureStack;
    await Future.wait(
      managers.map((manager) async {
        await _waitForPending(manager, (e, s) {
          firstFailure ??= e;
          firstFailureStack ??= s;
        });
        try {
          await manager.dispose();
        } catch (e, s) {
          firstFailure ??= e;
          firstFailureStack ??= s;
        }
      }),
    );
    if (firstFailure != null) {
      throw CachePurgeException.withCause(
        CacheName.media,
        firstFailure!,
        firstFailureStack ?? StackTrace.current,
      );
    }
  }

  static BaseCacheManager _createDefaultManager(
    String accountId,
    AccountCacheLocationProvider? cacheLocation,
    AccountCacheRepositoryFactory? createRepository,
    FileService? fileService,
    file.FileSystem? fileSystem,
    AccountCacheLifecycle lifecycle,
  ) {
    final namespace = _plankaImageCacheNamespace(accountId);
    final storageFileSystem = fileSystem ?? LocalFileSystem();
    final location = _AccountImageCacheLocation(
      cacheLocation ??
          () async => cachePlatformName() == 'linux'
              ? resolveCacheSupportLocation()
              : resolveTemporaryCacheLocation(),
    );
    final accountFileSystem = _AccountDirectoryFileSystem(
      fileSystem: storageFileSystem,
      location: location,
      namespace: namespace,
      accountId: accountId,
      lifecycle: lifecycle,
      generation: lifecycle.generationFor(accountId),
    );
    final requestService = fileService == null
        ? plankaImageFileService
        : _RedactingFileService(fileService);
    final repository = createRepository?.call(namespace);
    final accountFileService = _AccountFileService(
      accountId,
      lifecycle,
      requestService,
    );
    late final Config baseConfig;
    if (repository != null) {
      baseConfig = Config(
        namespace,
        repo: repository,
        fileSystem: accountFileSystem,
        fileService: accountFileService,
      );
    } else if (cachePermissionsApply || cacheLocation != null) {
      Future<Directory> Function()? resolveSupport;
      if (cacheLocation != null) {
        resolveSupport = location.resolve;
      } else if (cachePlatformName() == 'macos' &&
          !lifecycle.isUsable(accountId)) {
        resolveSupport = () async {
          final support = await resolveCacheSupportLocation(
            forMacOSIndexPurge: true,
          );
          return support.prepare();
        };
      }
      baseConfig = Config(
        namespace,
        repo: _OwnerOnlyCacheInfoRepository(
          namespace,
          resolveSupport: resolveSupport,
        ),
        fileSystem: accountFileSystem,
        fileService: accountFileService,
      );
    } else {
      baseConfig = Config(
        namespace,
        fileSystem: accountFileSystem,
        fileService: accountFileService,
      );
    }
    final config = Config(
      baseConfig.cacheKey,
      stalePeriod: baseConfig.stalePeriod,
      maxNrOfCacheObjects: baseConfig.maxNrOfCacheObjects,
      repo: _TrackedCacheInfoRepository(
        baseConfig.repo,
        lifecycle: lifecycle,
        accountId: accountId,
        generation: lifecycle.generationFor(accountId),
      ),
      fileSystem: _SafeFileSystem(baseConfig.fileSystem),
      fileService: baseConfig.fileService,
    );
    return CacheManager(config);
  }

  /// Creates the namespace directory owner-only and records its marker.
  static Future<_CacheNamespace> _accountDirectory(
    String namespace,
    _AccountImageCacheLocation location,
    file.FileSystem fileSystem,
  ) async {
    final base = await location.prepare();
    final namespaceDirectory = fileSystem.directory(
      p.join(base.path, namespace),
    );
    final existing = _imageNamespacePreparations[namespaceDirectory.path];
    if (existing != null) return existing;
    final preparation = _prepareAccountDirectory(
      base,
      namespaceDirectory,
      fileSystem,
    );
    _imageNamespacePreparations[namespaceDirectory.path] = preparation;
    try {
      final prepared = await preparation;
      if (identical(
        _imageNamespacePreparations[namespaceDirectory.path],
        preparation,
      )) {
        _imageNamespacePreparations.remove(namespaceDirectory.path);
      }
      return prepared;
    } catch (_) {
      if (identical(
        _imageNamespacePreparations[namespaceDirectory.path],
        preparation,
      )) {
        _imageNamespacePreparations.remove(namespaceDirectory.path);
      }
      rethrow;
    }
  }

  static Future<_CacheNamespace> _prepareAccountDirectory(
    Directory base,
    file.Directory namespaceDirectory,
    file.FileSystem fileSystem,
  ) async {
    await fileSystem.directory(base.path).create(recursive: true);
    if (cachePermissionsApply) await restrictCacheDirectory(base.path);
    await namespaceDirectory.create(recursive: true);
    // Mobile caches sit in app-private storage with no owner-only mode to set,
    // so there is no marker to write. A marker write could fail on a full or
    // read-only disk and block reads that need nothing from it.
    if (!cachePermissionsApply) {
      return _CacheNamespace(namespaceDirectory);
    }
    // Restricted on every preparation, even when the directory already exists:
    // a chmod that failed on an earlier attempt leaves it at the default mode.
    await restrictCacheDirectory(namespaceDirectory.path);
    return _CacheNamespace(namespaceDirectory);
  }

  Future<void> _waitForPending(
    BaseCacheManager? manager,
    void Function(Object, StackTrace) onFailure,
  ) async {
    if (manager case CacheManager concrete) {
      final repository = concrete.config.repo;
      if (repository is! _TrackedCacheInfoRepository) return;
      try {
        await repository.waitForPending();
      } catch (e, s) {
        onFailure(e, s);
      }
    }
  }

  Future<List<_CacheDeleteTarget>?> _mediaFiles(
    BaseCacheManager manager,
    void Function(Object, StackTrace) onFailure,
  ) async {
    if (manager case CacheManager concrete) {
      final repository = concrete.config.repo;
      final targets = <_CacheDeleteTarget>[];
      final fileSystem = _rawFileSystem(concrete.config.fileSystem);
      // Resolved once for the whole purge. Each resolution reads the platform
      // directories, so resolving it per entry repeats that work for every image.
      _CacheDeleteNamespace? namespace;
      var opened = false;
      try {
        // Purge must fail rather than list an empty index as an empty cache.
        // A failed open throws its cause, such as a permission failure.
        await _openForPurge(repository);
        opened = true;
        if (fileSystem case _AccountDirectoryFileSystem fs) {
          namespace = await fs.prepareExisting();
        }
        final objects = await repository.getAllObjects();
        for (final object in objects) {
          try {
            final target = namespace != null
                ? namespace.childFileForDeletion(object.relativePath)
                : _CacheDeleteTarget(
                    await concrete.config.fileSystem.createFile(
                      object.relativePath,
                    ),
                  );
            targets.add(target);
          } catch (e, s) {
            onFailure(e, s);
          }
        }
      } catch (e, s) {
        onFailure(e, s);
      } finally {
        if (opened) {
          try {
            await repository.close();
          } catch (e, s) {
            onFailure(e, s);
          }
        }
      }

      // The repository can be missing a row when its asynchronous metadata
      // insert failed. Enumerate the owned physical directory independently
      // so that orphan files are still deleted and verified on retry.
      try {
        if (namespace != null && await namespace.exists()) {
          await for (final entry in namespace.filesForDeletion(
            recursive: true,
            followLinks: false,
          )) {
            targets.add(entry);
          }
        }
      } catch (e, s) {
        onFailure(e, s);
      }

      final seen = <String>{};
      return targets.where((target) => seen.add(target.path)).toList();
    }
    return null;
  }

  Future<void> _verifyEmpty(BaseCacheManager manager) async {
    if (manager case CacheManager concrete) {
      final repository = concrete.config.repo;
      await _openForPurge(repository);
      try {
        final entries = await repository.getAllObjects();
        if (entries.isNotEmpty) {
          throw StateError('Media cache entries remain');
        }
      } finally {
        await repository.close();
      }
      final fileSystem = _rawFileSystem(concrete.config.fileSystem);
      if (fileSystem case _AccountDirectoryFileSystem fs) {
        final directory = await fs.prepareExisting();
        if (directory != null && await directory.exists()) {
          await for (final entry in directory.filesForDeletion(
            recursive: true,
            followLinks: false,
          )) {
            if (p.basename(entry.path) != _cacheTreeSweepMarker &&
                p.basename(entry.path) != _legacyOwnerOnlyMarker) {
              throw StateError('Media cache files remain');
            }
          }
        }
      }
    }
  }
}

bool get _usesSqliteIndex => cachePlatformName() == 'macos';

/// JSON cache metadata needs its own delayed writer so an index recreated after
/// removal still receives owner-only permissions. Tests replace this factory
/// to simulate a store whose open fails.
CacheInfoRepository Function(String index) indexStoreFactory = (index) {
  if (_usesSqliteIndex) return CacheObjectProvider(path: index);
  if (cachePermissionsApply) {
    return _OwnerOnlyJsonCacheInfoRepository(File(index));
  }
  return JsonCacheInfoRepository.withFile(File(index));
};

@visibleForTesting
Future<List<int>> Function(File file) cacheIndexReadBytes = (file) =>
    file.readAsBytes();

final class _OwnerOnlyJsonCacheInfoRepository extends CacheInfoRepository {
  _OwnerOnlyJsonCacheInfoRepository(this._file);

  final File _file;
  _CacheDeleteNamespace? _images;
  final Map<String, CacheObject> _cacheObjects = {};
  final Map<int, Map<String, dynamic>> _jsonCache = {};
  final Map<int, CacheObject> _cleanupCandidates = {};
  var _openConnections = 0;
  var _nextId = 1;
  Completer<bool>? _opening;
  Timer? _saveTimer;
  Future<void> _saveTail = Future<void>.value();
  void Function()? _stopImports;
  bool _retired = false;

  void retireWrites() {
    _retired = true;
    _saveTimer?.cancel();
    _saveTimer = null;
  }

  @override
  Future<bool> exists() => _file.exists();

  @override
  Future<bool> open() async {
    _openConnections++;
    final opening = _opening;
    if (opening != null) return opening.future;
    if (_openConnections > 1) return true;

    final attempt = Completer<bool>();
    _opening = attempt;
    unawaited(
      attempt.future.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
    );
    try {
      await serializeCacheSupportMutation('image-index-open', () async {
        await _readFile();
        _stopImports = watchImageIndexImports(_file.path, _importRows);
      });
      attempt.complete(true);
      return true;
    } catch (error, stackTrace) {
      _openConnections = 0;
      attempt.completeError(error, stackTrace);
      rethrow;
    } finally {
      if (identical(_opening, attempt)) _opening = null;
    }
  }

  void _importRows(List<ParsedCacheIndexEntry> rows) {
    if (_retired) return;
    for (final entry in rows) {
      final object = entry.cacheObject;
      // Preserve live keys and IDs, including edits still awaiting a save.
      if (_cacheObjects.containsKey(object.key)) continue;
      final id = _nextId++;
      _cacheObjects[object.key] = object.copyWith(id: id);
      _jsonCache[id] = {...entry.json, '_id': id};
    }
  }

  Future<void> _readFile() async {
    if (!await _file.exists()) {
      _cacheObjects.clear();
      _jsonCache.clear();
      _nextId = 1;
      return;
    }
    final bytes = await cacheIndexReadBytes(_file);
    final loadedObjects = <String, CacheObject>{};
    final loadedJson = <int, Map<String, dynamic>>{};
    var nextId = 1;
    final dynamic decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! List<dynamic>) {
        throw const FormatException('Cache index is not a JSON list');
      }
    } on Object catch (error, stackTrace) {
      logCacheFailure(
        'cache index metadata could not be parsed',
        error: redactDiagnostic(error),
        stackTrace: stackTrace,
      );
      try {
        await _preserveInvalidIndex();
      } catch (preserveError, preserveStackTrace) {
        logCacheFailure(
          'cache index metadata could not be preserved',
          error: preserveError,
          stackTrace: preserveStackTrace,
        );
        Error.throwWithStackTrace(preserveError, preserveStackTrace);
      }
      _cacheObjects.clear();
      _jsonCache.clear();
      _nextId = 1;
      return;
    }
    for (final entry in parseCacheIndexEntries(decoded)) {
      final id = entry.cacheObject.id!;
      loadedJson[id] = entry.json;
      loadedObjects[entry.cacheObject.key] = entry.cacheObject;
      if (id >= nextId) nextId = id + 1;
    }
    _cacheObjects
      ..clear()
      ..addAll(loadedObjects);
    _jsonCache
      ..clear()
      ..addAll(loadedJson);
    _nextId = nextId;
  }

  Future<void> _preserveInvalidIndex() async {
    final timestamp = DateTime.now().toUtc().microsecondsSinceEpoch;
    var attempt = 0;
    late File archived;
    do {
      final suffix = attempt == 0 ? '$timestamp' : '$timestamp-$attempt';
      archived = File('${_file.path}.corrupt-$suffix');
      attempt++;
    } while (await FileSystemEntity.type(
          archived.path,
          followLinks: false,
        ) !=
        FileSystemEntityType.notFound);
    await _file.rename(archived.path);
    await restrictCacheFile(archived.path);
  }

  @override
  Future<dynamic> updateOrInsert(CacheObject cacheObject) =>
      cacheObject.id == null ? insert(cacheObject) : update(cacheObject);

  @override
  Future<CacheObject> insert(
    CacheObject cacheObject, {
    bool setTouchedToNow = true,
  }) async {
    if (cacheObject.id != null) {
      throw ArgumentError("Inserted objects shouldn't have an existing id.");
    }
    final id = _nextId++;
    return _put(cacheObject.copyWith(id: id), setTouchedToNow);
  }

  @override
  Future<int> update(
    CacheObject cacheObject, {
    bool setTouchedToNow = true,
  }) async {
    if (cacheObject.id == null) {
      throw ArgumentError('Updated objects should have an existing id.');
    }
    _put(cacheObject, setTouchedToNow);
    return 1;
  }

  CacheObject _put(CacheObject cacheObject, bool setTouchedToNow) {
    final id = cacheObject.id!;
    if (id >= _nextId) _nextId = id + 1;
    final map = cacheObject.toMap(setTouchedToNow: setTouchedToNow);
    _jsonCache[id] = map;
    final updated = CacheObject.fromMap(map);
    _cacheObjects[updated.key] = updated;
    _scheduleSave();
    return updated;
  }

  @override
  Future<CacheObject?> get(String key) async => _cacheObjects[key];

  // CacheStore calls delete for a lookup whose file is already missing.
  @override
  Future<int> delete(int id) => _deleteRows([?_objectForId(id)]);

  CacheObject? _objectForId(int id) {
    final row = _jsonCache[id];
    if (row == null) return null;
    // Older rows without an explicit key use the URL as CacheObject.key.
    final key = row[CacheObject.columnKey] ?? row[CacheObject.columnUrl];
    final object = _cacheObjects[key];
    return object?.id == id ? object : null;
  }

  @override
  Future<int> deleteAll(Iterable<int> ids) {
    final images = _images;
    if (ids.isEmpty) return Future.value(0);
    if (images == null) return _deleteRows(ids.map(_objectForId).nonNulls);
    // CacheStore passes only IDs back. A refresh reuses the ID but replaces
    // the object, so retain the selected versions across the queue wait.
    final selected = <CacheObject>[
      for (final id in ids.toSet())
        ?(_cleanupCandidates.remove(id) ?? _objectForId(id)),
    ];
    // Order file removal with migration, snapshots and account removal.
    return serializeCacheSupportMutation('image-index-evict', () {
      return _deleteRows(selected, images);
    });
  }

  Future<int> _deleteRows(
    Iterable<CacheObject> selected, [
    _CacheDeleteNamespace? images,
  ]) async {
    var deleted = 0;
    // A migrated index can contain multiple keys for the same file.
    final references = <String, int>{};
    if (images != null) {
      for (final object in _cacheObjects.values) {
        references.update(object.relativePath, (n) => n + 1, ifAbsent: () => 1);
      }
    }
    for (final object in selected) {
      final key = object.key;
      if (!identical(_cacheObjects[key], object)) continue;
      if (images != null) {
        final name = object.relativePath;
        final count = references[name];
        if (count == null) continue; // Replaced during a previous unlink.
        if (count == 1) {
          try {
            if (p.basename(name) != name || name == '.' || name == '..') {
              throw ArgumentError.value(name, 'relativePath');
            }
            await images.childFileForDeletion(name).delete();
          } on PathNotFoundException {
            // A missing file still needs its index row removed.
          } catch (error, stackTrace) {
            logCacheFailure(
              'image eviction failed',
              error: error,
              stackTrace: stackTrace,
            );
            continue;
          }
          if (!identical(_cacheObjects[key], object)) continue;
        }
        references[name] = count - 1;
      }
      _cacheObjects.remove(key);
      _jsonCache.remove(object.id);
      deleted++;
    }
    if (deleted > 0 && _openConnections > 0) _scheduleSave();
    return deleted;
  }

  @override
  Future<List<CacheObject>> getAllObjects() async =>
      _cacheObjects.values.toList();

  // CacheStore removes the memory entries and passes their ids to deleteAll.
  // Give it no local filename to unlink relative to the working directory.
  CacheObject _forCleanup(CacheObject object) {
    if (_images == null) return object;
    _cleanupCandidates.putIfAbsent(object.id!, () => object);
    return object.copyWith(relativePath: '');
  }

  @override
  Future<List<CacheObject>> getObjectsOverCapacity(int capacity) async {
    final sorted = _cacheObjects.values.toList()
      ..sort((left, right) => left.touched!.compareTo(right.touched!));
    if (sorted.length <= capacity) return [];
    return sorted.take(sorted.length - capacity).map(_forCleanup).toList();
  }

  @override
  Future<List<CacheObject>> getOldObjects(Duration maxAge) async {
    final oldest = DateTime.now().subtract(maxAge);
    return _cacheObjects.values
        .where((object) => object.touched!.isBefore(oldest))
        .map(_forCleanup)
        .toList();
  }

  @override
  Future<bool> close() async {
    if (_openConnections == 0) return false;
    _openConnections--;
    if (_retired) {
      // Removal must drain even a snapshot already writing when the account
      // was retired, without publishing another snapshot on close.
      _stopImports?.call();
      _stopImports = null;
      await deleteDataFile();
      return _openConnections == 0;
    }
    if (_openConnections > 0) return false;
    _saveTimer?.cancel();
    _saveTimer = null;
    try {
      await _saveSnapshot();
    } finally {
      _stopImports?.call();
      _stopImports = null;
    }
    return true;
  }

  @override
  Future<void> deleteDataFile() async {
    _saveTimer?.cancel();
    _saveTimer = null;
    try {
      await _saveTail;
    } catch (error, stackTrace) {
      logCacheFailure(
        'cache index persistence failed before deletion',
        error: error,
        stackTrace: stackTrace,
      );
    }
    _cacheObjects.clear();
    _jsonCache.clear();
    _cleanupCandidates.clear();
    _nextId = 1;
    await serializeCacheSupportMutation('image-index-delete', () {
      return deleteOwnedLegacyCacheEntry(_file.path, allowDirectory: false);
    });
  }

  void _scheduleSave() {
    if (_retired) return;
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(seconds: 3), () {
      _saveTimer = null;
      unawaited(
        _saveSnapshot().catchError((Object error, StackTrace stackTrace) {
          logCacheFailure(
            'cache index persistence failed',
            error: error,
            stackTrace: stackTrace,
          );
        }),
      );
    });
  }

  Future<void> _saveSnapshot() {
    final save = serializeCacheSupportMutation('image-index-save', () {
      return writeCacheFile(_file, jsonEncode(_jsonCache.values.toList()));
    });
    _saveTail = save;
    return save;
  }
}

sealed class _IndexStoreState {
  const _IndexStoreState();
}

final class _IndexStoreAbsent extends _IndexStoreState {
  const _IndexStoreAbsent();
}

final class _IndexStoreCreating extends _IndexStoreState {
  const _IndexStoreCreating(this.future);

  final Future<_IndexStoreReady> future;
}

final class _IndexStoreReady extends _IndexStoreState {
  const _IndexStoreReady(this.index, this.repository, this.openState);

  final String index;
  final CacheInfoRepository repository;
  final _IndexOpenState openState;
}

final class _IndexConnection {
  _IndexConnection(this.close);

  final Future<bool> Function() close;
  var closing = false;
}

/// Connection counts and their memos belong to one ready store. Replacing or
/// discarding the store therefore also discards every memo tied to it.
final class _IndexOpenState {
  final List<_IndexConnection> _closeConnections = [];
  Future<void>? _opening;
  Future<void>? _ready;

  int get _connectionCount => _closeConnections.length;

  Future<void> connected(
    Future<bool> Function() open,
    Future<bool> Function() close,
  ) async {
    if (!await open()) throw _cacheInfoOpenFailure();
    _closeConnections.add(_IndexConnection(close));
  }

  Future<bool> _closeConnection(Future<bool> Function() close) async {
    var connectionIndex = -1;
    for (var index = _closeConnections.length - 1; index >= 0; index--) {
      if (!_closeConnections[index].closing) {
        connectionIndex = index;
        break;
      }
    }
    if (connectionIndex < 0) return close();
    final connection = _closeConnections[connectionIndex]..closing = true;
    try {
      return await connection.close();
    } finally {
      _closeConnections.remove(connection);
      if (_closeConnections.isEmpty) _ready = null;
    }
  }

  void _setOpening(Future<void> attempt) => _opening = attempt;

  void _clearOpening(Future<void> attempt) {
    if (identical(_opening, attempt)) _opening = null;
  }

  void _setReady(Future<void> attempt) => _ready = attempt;

  void _clearReady(Future<void> attempt) {
    if (identical(_ready, attempt)) _ready = null;
  }
}

/// Opens [repository] for a purge or verify. Each failure is thrown, so the
/// purge reports its cause and never lists an index it could not open.
Future<void> _openForPurge(CacheInfoRepository repository) {
  if (repository is _TrackedCacheInfoRepository) {
    return repository.openOrThrow();
  }
  return _openOrThrowFor(repository);
}

Future<void> _openOrThrowFor(CacheInfoRepository repository) async {
  try {
    if (!await repository.open()) throw _cacheInfoOpenFailure();
  } on CacheOperationException {
    rethrow;
  } catch (error, stackTrace) {
    throw CacheOperationException.withCause(
      CacheOperation.openCacheInfo,
      error,
      stackTrace,
    );
  }
}

CacheOperationException _cacheInfoOpenFailure([RedactedCacheCause? cause]) {
  final failure =
      cause ??
      RedactedCacheCause(
        StateError('The cache info repository reported a failed open'),
        StackTrace.current,
      );
  return CacheOperationException.withCause(
    CacheOperation.openCacheInfo,
    failure,
    failure.stackTrace,
  );
}

/// Metadata store for the default image cache on Linux and macOS.
///
/// flutter_cache_manager keeps its index in the application support directory
/// with default permissions: a JSON file on Linux, an sqflite database (with
/// journal sidecars) on macOS. This store resolves that location on first use,
/// makes the directory owner-only before the index is created in it, and
/// restricts the index and its sidecars each time it opens or closes. A new
/// Linux JSON index is created owner-only up front, because the library's
/// delayed first save would otherwise create it with default permissions.
/// Files created later sit in the owner-only directory, so other local users
/// cannot reach them.
class _OwnerOnlyCacheInfoRepository implements CacheInfoRepository {
  _OwnerOnlyCacheInfoRepository(
    this._namespace, {
    Future<Directory> Function()? resolveSupport,
  }) : _resolveSupport = resolveSupport ?? prepareCacheSupportDirectory;

  final String _namespace;
  final Future<Directory> Function() _resolveSupport;
  _IndexStoreState _storeState = const _IndexStoreAbsent();
  bool _writesRetired = false;

  void retireWrites() {
    _writesRetired = true;
    final store = _readyStore?.repository;
    if (store is _OwnerOnlyJsonCacheInfoRepository) store.retireWrites();
  }

  _IndexStoreReady? get _readyStore {
    final state = _storeState;
    return state is _IndexStoreReady ? state : null;
  }

  /// A failed creation is not kept: the next call creates the store again, so
  /// a permission problem that was fixed in the meantime does not stick.
  Future<_IndexStoreReady> get _store {
    switch (_storeState) {
      case _IndexStoreReady():
        return Future.value(_storeState as _IndexStoreReady);
      case _IndexStoreCreating(:final future):
        return future;
      case _IndexStoreAbsent():
        break;
    }
    final attempt = _createStore();
    final creating = _IndexStoreCreating(attempt);
    _storeState = creating;
    unawaited(
      attempt.then<void>(
        (_) {},
        onError: (Object _, StackTrace _) {
          if (identical(_storeState, creating)) {
            _storeState = const _IndexStoreAbsent();
          }
        },
      ),
    );
    return attempt;
  }

  Future<_IndexStoreReady> _createStore() async {
    final support = await _resolveSupport();
    await support.create(recursive: true);
    await restrictCacheDirectory(support.path);
    final index = p.join(
      support.path,
      _usesSqliteIndex ? '$_namespace.db' : '$_namespace.json',
    );
    await restrictCacheIndex(index);
    if (!_usesSqliteIndex) {
      await serializeCacheSupportMutation('image-index-create', () async {
        final file = File(index);
        if (!await file.exists()) await writeCacheFile(file, '[]');
      });
    }
    final store = indexStoreFactory(index);
    if (_writesRetired && store is _OwnerOnlyJsonCacheInfoRepository) {
      store.retireWrites();
    }
    final ready = _IndexStoreReady(index, store, _IndexOpenState());
    _storeState = ready;
    return ready;
  }

  Future<void> _restrictIndex(_IndexStoreReady ready) async {
    await restrictCacheIndex(ready.index);
  }

  /// Opens [store] and restricts the index. If the restriction fails, the
  /// connection just opened is released before the error is raised, so no
  /// store is left open on an index other users may read. If the open itself
  /// fails, [store] is discarded when it has no other open connections: a store
  /// whose open threw can leave its own connection pending, so a later open
  /// would wait forever.
  Future<void> _connect(_IndexStoreReady ready) async {
    final store = ready.repository;
    final openState = ready.openState;
    // Validate the index path before the repository opens it. Closing a store
    // after a failed post-open check can write through a symlink.
    await _restrictIndex(ready);
    try {
      await openState.connected(store.open, store.close);
    } catch (_) {
      if (openState._connectionCount == 0) _discard(ready);
      rethrow;
    }
    try {
      await _restrictIndex(ready);
    } catch (error, stackTrace) {
      try {
        await openState._closeConnection(store.close);
      } catch (closeError, closeStack) {
        logCacheFailure(
          'cache index close failed after restriction',
          error: closeError,
          stackTrace: closeStack,
        );
      }
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  /// Forgets [store] after its open failed. The next request creates a new
  /// store, so a failure that was fixed in the meantime does not stick.
  void _discard(_IndexStoreReady ready) {
    final state = _readyStore;
    if (!identical(state, ready)) return;
    _storeState = const _IndexStoreAbsent();
  }

  /// Throws unless the index can be used owner-only. Every request admitted to
  /// the cache awaits this: the library never settles a lookup whose
  /// repository failed to open, so the failure has to surface here instead. A
  /// failure is not kept, so the next request tries again.
  Future<void> ensureReady(_CacheNamespace? namespace) async {
    final ready = await _store;
    final store = ready.repository;
    if (store is _OwnerOnlyJsonCacheInfoRepository && namespace != null) {
      store._images = namespace.forDeletion();
    }
    final openState = ready.openState;
    final existing = openState._ready;
    if (existing != null) return existing;
    final attempt = _prepare(ready, openState);
    openState._setReady(attempt);
    unawaited(
      attempt.then<void>(
        (_) {},
        onError: (Object _, StackTrace _) {
          openState._clearReady(attempt);
        },
      ),
    );
    return attempt;
  }

  Future<void> _prepare(
    _IndexStoreReady ready,
    _IndexOpenState openState,
  ) async {
    if (openState._connectionCount > 0) {
      await _restrictIndex(ready);
    } else {
      try {
        await _ensureOpen(ready, openState);
      } on CacheOperationException {
        rethrow;
      } catch (error, stackTrace) {
        throw CacheOperationException.withCause(
          CacheOperation.openCacheInfo,
          error,
          stackTrace,
        );
      }
    }
  }

  /// Joins the library's initial open, or opens after a failed attempt.
  /// Explicit purge opens use [_connect] directly because each one has its own
  /// matching close.
  Future<void> _ensureOpen(_IndexStoreReady ready, _IndexOpenState openState) {
    if (openState._connectionCount > 0) return Future.value();
    final existing = openState._opening;
    if (existing != null) return existing;
    final attempt = _connect(ready);
    openState._setOpening(attempt);

    unawaited(
      attempt.then<void>(
        (_) => openState._clearOpening(attempt),
        onError: (Object _, StackTrace _) => openState._clearOpening(attempt),
      ),
    );
    return attempt;
  }

  @override
  Future<bool> exists() async => (await _store).repository.exists();

  /// Purge needs its own connection and the cause of any failed open.
  Future<void> openOrThrow() async {
    try {
      await _connect(await _store);
    } on CacheOperationException {
      rethrow;
    } catch (error, stackTrace) {
      throw CacheOperationException.withCause(
        CacheOperation.openCacheInfo,
        error,
        stackTrace,
      );
    }
  }

  /// The library's initial open is shared with [ensureReady]. Only expected
  /// storage failures and refused connections are reported as `false`.
  @override
  Future<bool> open() async {
    try {
      final ready = await _store;
      if (ready.openState._connectionCount > 0) {
        await _connect(ready);
      } else {
        await _ensureOpen(ready, ready.openState);
      }
      return true;
    } catch (e, stackTrace) {
      if (e is! FileSystemException &&
          e is! CachePermissionException &&
          e is! CacheOperationException) {
        throw CacheOperationException.withCause(
          CacheOperation.openCacheInfo,
          e,
          stackTrace,
        );
      }
      logCacheFailure(
        'cache index not opened',
        error: e,
        stackTrace: stackTrace,
      );
      return false;
    }
  }

  @override
  Future<dynamic> updateOrInsert(CacheObject cacheObject) async =>
      (await _store).repository.updateOrInsert(cacheObject);

  @override
  Future<CacheObject> insert(
    CacheObject cacheObject, {
    bool setTouchedToNow = true,
  }) async => (await _store).repository.insert(
    cacheObject,
    setTouchedToNow: setTouchedToNow,
  );

  @override
  Future<CacheObject?> get(String key) async =>
      (await _store).repository.get(key);

  @override
  Future<int> delete(int id) async => (await _store).repository.delete(id);

  @override
  Future<int> deleteAll(Iterable<int> ids) async =>
      await _cleanupRepository?.deleteAll(ids) ?? 0;

  @override
  Future<int> update(
    CacheObject cacheObject, {
    bool setTouchedToNow = true,
  }) async => (await _store).repository.update(
    cacheObject,
    setTouchedToNow: setTouchedToNow,
  );

  @override
  Future<List<CacheObject>> getAllObjects() async =>
      (await _store).repository.getAllObjects();

  // CacheStore's delayed cleanup can fire after disposal. It must not
  // query a closed SQLite connection or recreate a discarded store.
  CacheInfoRepository? get _cleanupRepository {
    final ready = _readyStore;
    if (ready == null ||
        !ready.openState._closeConnections.any((c) => !c.closing)) {
      return null;
    }
    return ready.repository;
  }

  @override
  Future<List<CacheObject>> getObjectsOverCapacity(int capacity) async =>
      await _cleanupRepository?.getObjectsOverCapacity(capacity) ?? const [];

  @override
  Future<List<CacheObject>> getOldObjects(Duration maxAge) async =>
      await _cleanupRepository?.getOldObjects(maxAge) ?? const [];

  @override
  Future<bool> close() async {
    final state = _storeState;
    if (state is _IndexStoreAbsent) return true;
    final ready = state is _IndexStoreReady
        ? state
        : await (state as _IndexStoreCreating).future;
    final store = ready.repository;
    final openState = ready.openState;
    final closed = openState._connectionCount > 0
        ? await openState._closeConnection(store.close)
        : await store.close();
    await _restrictIndex(ready);
    return closed;
  }

  @override
  Future<void> deleteDataFile() async =>
      (await _store).repository.deleteDataFile();
}

/// Tracks cache metadata writes that flutter_cache_manager starts without
/// awaiting. Removal must wait for those futures before deleting and verifying
/// the namespace, otherwise a late repository update can recreate an entry
/// after the cold check has passed.
class _TrackedCacheInfoRepository extends CacheInfoRepository {
  _TrackedCacheInfoRepository(
    this._delegate, {
    this._lifecycle,
    this._accountId,
    this._generation,
  });

  final CacheInfoRepository _delegate;
  final AccountCacheLifecycle? _lifecycle;
  final String? _accountId;
  final int? _generation;
  final _TrackedCacheOperation _unowned = _TrackedCacheOperation();
  var _writesRetired = false;

  void retireWrites() {
    _writesRetired = true;
    final delegate = _delegate;
    if (delegate is _OwnerOnlyCacheInfoRepository) {
      delegate.retireWrites();
    }
  }

  _TrackedCacheOperation beginOperation() => _TrackedCacheOperation();

  /// See [_OwnerOnlyCacheInfoRepository.ensureReady]. Repositories without an
  /// owner-only index have nothing to check.
  Future<void> ensureReady(_CacheNamespace? namespace) async {
    final delegate = _delegate;
    if (delegate is _OwnerOnlyCacheInfoRepository) {
      await delegate.ensureReady(namespace);
    }
  }

  _TrackedCacheOperation get _currentOperation =>
      _TrackedCacheOperation.current ?? _unowned;

  Future<T> _track<T>(Future<T> operation) {
    _trackCompletion(operation);
    return operation;
  }

  void _trackCompletion<T>(Future<T> operation) {
    final tracking = _currentOperation;
    final done = Completer<void>();
    final marker = done.future;
    tracking.pending.add(marker);
    operation.then<void>(
      (_) {
        _complete(tracking, marker, done);
      },
      onError: (Object error, StackTrace stackTrace) {
        final failure = CacheOperationException.withCause(
          CacheOperation.cache,
          error,
          stackTrace,
        );
        tracking.failures.add(
          _TrackedRepositoryFailure(failure, failure.cause.stackTrace),
        );
        logCacheFailure(
          'cache metadata write failed',
          error: failure.cause,
          stackTrace: failure.cause.stackTrace,
        );
        _complete(tracking, marker, done);
      },
    );
  }

  void _complete(
    _TrackedCacheOperation tracking,
    Future<void> marker,
    Completer<void> done,
  ) {
    tracking.pending.remove(marker);
    if (!done.isCompleted) done.complete();
  }

  Future<void> waitForPending([_TrackedCacheOperation? tracking]) async {
    final operation = tracking ?? _unowned;
    while (operation.pending.isNotEmpty) {
      await Future.wait(operation.pending.toList());
    }
    operation.checkFileAccess();
    if (operation.failures.isNotEmpty) {
      final failure = operation.failures.first;
      operation.failures.clear();
      Error.throwWithStackTrace(failure.error, failure.stackTrace);
    }
  }

  @override
  Future<bool> exists() => _delegate.exists();

  @override
  Future<bool> open() =>
      _writesRetired ? Future<bool>.value(false) : _track(_openForManager());

  // CacheStore starts open().then(...) without an error handler. Requests
  // join the underlying open through ensureReady(), and purge uses
  // openOrThrow(). A failed startup attempt must not poison later disposal.
  Future<bool> _openForManager() async {
    try {
      return await _delegate.open();
    } on CacheOperationException catch (error, stackTrace) {
      logCacheFailure(
        'cache index not opened',
        error: error.cause,
        stackTrace: stackTrace,
      );
      return false;
    }
  }

  /// [open] for a purge or verify. A failed open throws its cause rather than
  /// reporting false, so the purge names the real failure.
  Future<void> openOrThrow() {
    final delegate = _delegate;
    if (delegate is _OwnerOnlyCacheInfoRepository) {
      return _track(delegate.openOrThrow());
    }
    return _track(_openOrThrowFor(delegate));
  }

  @override
  Future<dynamic> updateOrInsert(CacheObject cacheObject) {
    if (_writesRetired) return Future<dynamic>.value(null);
    AccountCacheLease? lease;
    final lifecycle = _lifecycle;
    final accountId = _accountId;
    final generation = _generation;
    if (lifecycle != null && accountId != null && generation != null) {
      try {
        // CacheManager starts this write without awaiting it. Admit the
        // metadata mutation itself, not only the caller that started the
        // response, so a late 304 update remains inside removal's drain.
        lease = lifecycle.acquire(accountId, generation: generation);
      } on AccountCacheClosedException {
        // An old-generation write that starts after removal is already closed
        // must be a no-op. Returning a completed future also prevents the
        // third-party cache manager's unhandled `.then` chain from surfacing a
        // raw backend error.
        return Future<dynamic>.value(null);
      }
    }

    late final Future<dynamic> operation;
    try {
      operation = _delegate.updateOrInsert(cacheObject);
    } catch (_) {
      lease?.release();
      rethrow;
    }
    final guarded = operation.then<dynamic>(
      (value) {
        // The lifecycle lease keeps removal behind the actual backend future.
        // A generation that was closed while the write was in flight is
        // deleted by the purge after this future settles.
        lease?.release();
        return value;
      },
      onError: (Object error, StackTrace stackTrace) {
        lease?.release();
        return Future<dynamic>.error(error, stackTrace);
      },
    );
    _trackCompletion(guarded);
    // CacheManager.putFile intentionally does not await this operation. Keep
    // its returned future error-free so the tracked, sanitized failure is
    // surfaced by the owning handle instead of as an unhandled exception.
    return guarded.catchError((Object _, StackTrace _) => null);
  }

  Future<T> _trackWrite<T>(Future<T> Function() action, T retiredValue) {
    if (_writesRetired) return Future<T>.value(retiredValue);
    return _track(action());
  }

  @override
  Future<CacheObject> insert(
    CacheObject cacheObject, {
    bool setTouchedToNow = true,
  }) => _trackWrite<CacheObject>(
    () => _delegate.insert(cacheObject, setTouchedToNow: setTouchedToNow),
    cacheObject,
  );

  @override
  Future<CacheObject?> get(String key) => _delegate.get(key);

  @override
  Future<int> delete(int id) {
    // CacheStore interprets an inaccessible file as missing. Preserve its
    // row and let the owning request report the failure at settlement.
    if (_currentOperation.fileFailure != null) return Future.value(0);
    return _trackWrite<int>(() => _delegate.delete(id), 0);
  }

  @override
  Future<int> deleteAll(Iterable<int> ids) =>
      _trackWrite<int>(() => _delegate.deleteAll(ids), 0);

  @override
  Future<int> update(CacheObject cacheObject, {bool setTouchedToNow = true}) =>
      _trackWrite<int>(
        () => _delegate.update(cacheObject, setTouchedToNow: setTouchedToNow),
        0,
      );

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
  Future<void> deleteDataFile() =>
      _writesRetired ? Future<void>.value() : _delegate.deleteDataFile();
}

@visibleForTesting
CacheInfoRepository trackCacheInfoRepositoryForTesting(
  CacheInfoRepository delegate,
) => _TrackedCacheInfoRepository(delegate);

/// Creates the owner-only index repository used to exercise concurrent opens.
@visibleForTesting
CacheInfoRepository ownerOnlyCacheInfoRepositoryForTesting(String namespace) =>
    _OwnerOnlyCacheInfoRepository(namespace);

class _TrackedRepositoryFailure {
  _TrackedRepositoryFailure(this.error, this.stackTrace);

  final Object error;
  final StackTrace stackTrace;
}

class _TrackedCacheOperation {
  static _TrackedCacheOperation? get current =>
      Zone.current[_cacheOperationZoneKey] as _TrackedCacheOperation?;

  final Set<Future<void>> pending = {};
  final List<_TrackedRepositoryFailure> failures = [];
  CachePermissionException? fileFailure;
  PoolResource? fetchSlot;

  void checkFileAccess() {
    final failure = fileFailure;
    if (failure != null) throw failure;
  }
}

final Object _cacheOperationZoneKey = Object();

/// Logs a backend failure with its redacted cause and stack, then returns the
/// exception callers receive. The exception keeps the same redacted cause.
CacheOperationException _cacheOperationFailure(
  CacheOperation operation,
  Object error,
  StackTrace stackTrace,
) {
  if (error is CacheOperationException &&
      error.operation == CacheOperation.openCacheInfo) {
    logCacheFailure(
      'cache openCacheInfo failed',
      error: error.cause,
      stackTrace: error.cause.stackTrace,
    );
    return error;
  }
  final failure = CacheOperationException.withCause(
    operation,
    error,
    stackTrace,
    detail: error is CachePermissionException ? error.message : null,
  );
  logCacheFailure(
    'cache ${operation.name} failed',
    error: failure.cause,
    stackTrace: failure.cause.stackTrace,
  );
  return failure;
}

/// A per-account view over a cache backend. Every operation is admitted by the
/// shared lifecycle, including operations started through a handle retained by
/// a widget before account removal began.
class _AccountCacheHandle implements BaseCacheManager {
  _AccountCacheHandle(
    this._accountId,
    this._manager,
    this._lifecycle,
    this._generation,
  );

  final String _accountId;
  final BaseCacheManager _manager;
  final AccountCacheLifecycle _lifecycle;
  final int _generation;

  int get generation => _generation;

  String _safeUrl(String url) => cacheSafeUrl(url);

  Map<String, String> _requestHeaders(
    String url,
    Map<String, String>? headers,
  ) => {...?headers, _originalMediaUrlHeader: url};

  String _safeKey(String? key, String url) {
    final candidate = key ?? cacheIdentityUrl(url);
    if (RegExp(r'^planka-image-[0-9a-f]{64}$').hasMatch(candidate)) {
      return candidate;
    }
    return 'planka-cache-${sha256.convert(utf8.encode(candidate))}';
  }

  _TrackedCacheOperation? _beginBackendOperation() {
    if (_manager case CacheManager concrete) {
      final repository = concrete.config.repo;
      if (repository is _TrackedCacheInfoRepository) {
        return repository.beginOperation();
      }
    }
    return null;
  }

  Future<T> _runInBackendOperation<T>(
    _TrackedCacheOperation? operation,
    Future<T> Function() action,
  ) {
    if (operation == null) return action();
    return runZoned(action, zoneValues: {_cacheOperationZoneKey: operation});
  }

  T _callInBackendOperation<T>(
    _TrackedCacheOperation? operation,
    T Function() action,
  ) {
    if (operation == null) return action();
    return runZoned(action, zoneValues: {_cacheOperationZoneKey: operation});
  }

  Future<void> _settleBackend(_TrackedCacheOperation? operation) async {
    if (_manager case CacheManager concrete) {
      final repository = concrete.config.repo;
      if (repository is _TrackedCacheInfoRepository) {
        // CacheManager.putFile and WebHelper._manageResponse intentionally
        // start metadata updates without awaiting them. Give that handoff one
        // event-loop turn, then wait for the tracked operation itself.
        await Future<void>.delayed(Duration.zero);
        await repository.waitForPending(operation);
      }
    }
  }

  /// Shared permission setup for the namespace and its index. It runs before a
  /// request reaches the cache library, because the library does not settle a
  /// request whose file creation or index lookup throws. A failure here comes
  /// back to the caller as a cache error, and the next request tries again.
  Future<void> _admit(BaseCacheManager manager) async {
    if (manager case CacheManager concrete) {
      final fileSystem = _rawFileSystem(concrete.config.fileSystem);
      final namespace = fileSystem is _AccountDirectoryFileSystem
          ? await fileSystem.prepare()
          : null;
      final repository = concrete.config.repo;
      if (repository is _TrackedCacheInfoRepository) {
        await repository.ensureReady(namespace);
      }
    }
  }

  Future<T> _run<T>(
    CacheOperation operation,
    Future<T> Function() action, {
    bool admit = true,
  }) async {
    final lease = _lifecycle.acquire(_accountId, generation: _generation);
    final backendOperation = _beginBackendOperation();
    try {
      try {
        if (admit) await _admit(_manager);
        final result = await _runInBackendOperation(backendOperation, action);
        await _settleBackend(backendOperation);
        lease.ensureOpen();
        return result;
      } catch (e, stackTrace) {
        if (e is AccountCacheClosedException) rethrow;
        throw _cacheOperationFailure(operation, e, stackTrace);
      }
    } finally {
      backendOperation?.fetchSlot?.release();
      lease.release();
    }
  }

  Stream<T> _stream<T>(CacheOperation operation, Stream<T> Function() create) {
    final lease = _lifecycle.acquire(_accountId, generation: _generation);
    final backendOperation = _beginBackendOperation();
    final controller = StreamController<T>();
    StreamSubscription<T>? subscription;
    final sourceSettled = Completer<void>();
    final bufferedFileInfos = <T>[];
    Future<void>? backendSettlement;
    var released = false;
    var listened = false;
    var sourceFailed = false;

    void release() {
      if (released) return;
      released = true;
      lease.release();
    }

    void markSourceSettled() {
      if (sourceSettled.isCompleted) return;
      backendOperation?.fetchSlot?.release();
      sourceSettled.complete();
    }

    Future<void> settleBackend() =>
        backendSettlement ??= _settleBackend(backendOperation);

    controller.onListen = () {
      if (listened) return;
      listened = true;
      if (lease.wasClosed) {
        unawaited(controller.close());
        release();
        return;
      }
      Stream<T> source;
      try {
        // The request is handed to the library only after admission succeeds.
        // An admission failure arrives as this stream's error.
        source = _callInBackendOperation(
          backendOperation,
          () =>
              Stream.fromFuture(_admit(_manager)).asyncExpand((_) => create()),
        );
      } catch (e, stackTrace) {
        if (e is AccountCacheClosedException) {
          controller.addError(e);
        } else {
          controller.addError(
            CacheOperationException.withCause(operation, e, stackTrace),
          );
        }
        unawaited(controller.close());
        release();
        return;
      }
      final shared = source.asBroadcastStream();
      subscription = _callInBackendOperation(
        backendOperation,
        () => shared.listen(
          (value) {
            if (lease.wasClosed || controller.isClosed) return;
            if (value is FileInfo) {
              // WebHelper emits FileInfo before its intentionally unawaited
              // metadata update completes. Hold that success until the tracked
              // repository has settled, so a failed metadata commit cannot be
              // presented as a usable stream result.
              bufferedFileInfos.add(value);
            } else {
              controller.add(value);
            }
          },
          onError: (Object error, StackTrace stackTrace) {
            sourceFailed = true;
            bufferedFileInfos.clear();
            if (controller.isClosed) return;
            controller.addError(
              lease.wasClosed
                  ? AccountCacheClosedException()
                  : _cacheOperationFailure(operation, error, stackTrace),
            );
          },
          onDone: () async {
            markSourceSettled();
            Object? settlementError;
            StackTrace? settlementStack;
            try {
              // A source error still leaves the cache backend free to finish
              // an already-admitted metadata write. Do not release the
              // lifecycle lease until that handoff settles, even when the
              // output error has already been delivered.
              await settleBackend();
            } catch (error, stackTrace) {
              settlementError = error is CacheOperationException
                  ? error
                  : _cacheOperationFailure(operation, error, stackTrace);
              settlementStack = stackTrace;
            }
            if (settlementError != null && !sourceFailed) {
              bufferedFileInfos.clear();
              if (!controller.isClosed) {
                controller.addError(
                  settlementError,
                  settlementStack ?? StackTrace.current,
                );
              }
            } else if (!sourceFailed &&
                !lease.wasClosed &&
                !controller.isClosed) {
              for (final value in bufferedFileInfos) {
                controller.add(value);
              }
            }
            bufferedFileInfos.clear();
            await controller.close();
            release();
          },
        ),
      );
      // Keep a passive subscription so a failed cancellation cannot make the
      // source's later close invisible. The source is drained while removal
      // is closed, and the lease is released only after that signal.
      _callInBackendOperation(
        backendOperation,
        () => shared.listen(
          (_) {},
          onError: (Object _, StackTrace _) {},
          onDone: markSourceSettled,
        ),
      );
    };
    // The source is deliberately drained rather than cancelled on consumer
    // cancellation. A cache backend may still be committing a file after its
    // subscription is cancelled; the purge must wait for source completion.
    controller.onCancel = () {};
    var settlementFailureReported = false;
    void reportSettlementFailure(Object error, StackTrace stackTrace) {
      if (settlementFailureReported) return;
      settlementFailureReported = true;
      logCacheFailure(
        'image cache source settlement failed during removal',
        error: error,
        stackTrace: stackTrace,
      );
      lease.reportRemovalFailure();
    }

    Future<void> finishAfterSource() async {
      try {
        await sourceSettled.future;
        await settleBackend();
      } catch (error, stackTrace) {
        reportSettlementFailure(error, stackTrace);
      }
      if (!controller.isClosed) unawaited(controller.close());
      release();
    }

    lease.onRemoval(() async {
      if (subscription == null) {
        // A lazy stream can be admitted and returned without ever acquiring a
        // source subscription. Closing its controller waits for a listener
        // that may never arrive, so releasing this lease is the complete
        // quiescence proof.
        release();
        return;
      }
      try {
        await sourceSettled.future.timeout(_lifecycle.removalTimeout);
        await settleBackend();
      } on TimeoutException {
        // Return a bounded failure to removal, but keep this lease active until
        // the source's independent completion signal proves quiescence.
        lease.reportRemovalFailure();
        if (!controller.isClosed) unawaited(controller.close());
        unawaited(finishAfterSource());
        return;
      } catch (error, stackTrace) {
        reportSettlementFailure(error, stackTrace);
        if (!controller.isClosed) unawaited(controller.close());
        unawaited(finishAfterSource());
        return;
      }
      if (!controller.isClosed) unawaited(controller.close());
      release();
    });
    return controller.stream;
  }

  @override
  Future<file.File> getSingleFile(
    String url, {
    String? key,
    Map<String, String>? headers,
  }) => _run(
    CacheOperation.getSingleFile,
    () => _manager.getSingleFile(
      _safeUrl(url),
      key: _safeKey(key, url),
      headers: _requestHeaders(url, headers),
    ),
  );

  @override
  @Deprecated('Prefer to use the new getFileStream method')
  Stream<FileInfo> getFile(
    String url, {
    String? key,
    Map<String, String>? headers,
  }) => _stream(
    CacheOperation.getFile,
    () => _manager
        .getFileStream(
          _safeUrl(url),
          key: _safeKey(key, url),
          headers: _requestHeaders(url, headers),
        )
        .where((response) => response is FileInfo)
        .cast<FileInfo>(),
  );

  @override
  Stream<FileResponse> getFileStream(
    String url, {
    String? key,
    Map<String, String>? headers,
    bool withProgress = false,
  }) => _stream(
    CacheOperation.getFileStream,
    () => _manager.getFileStream(
      _safeUrl(url),
      key: _safeKey(key, url),
      headers: _requestHeaders(url, headers),
      withProgress: withProgress,
    ),
  );

  @override
  Future<FileInfo> downloadFile(
    String url, {
    String? key,
    Map<String, String>? authHeaders,
    bool force = false,
  }) => _run(
    CacheOperation.downloadFile,
    () => _manager.downloadFile(
      _safeUrl(url),
      key: _safeKey(key, url),
      authHeaders: _requestHeaders(url, authHeaders),
      force: force,
    ),
  );

  @override
  Future<FileInfo?> getFileFromCache(
    String key, {
    bool ignoreMemCache = false,
  }) => _run(
    CacheOperation.getFileFromCache,
    () => _manager.getFileFromCache(
      _safeKey(key, key),
      ignoreMemCache: ignoreMemCache,
    ),
  );

  @override
  Future<FileInfo?> getFileFromMemory(String key) => _run(
    CacheOperation.getFileFromMemory,
    () => _manager.getFileFromMemory(_safeKey(key, key)),
  );

  @override
  Future<file.File> putFile(
    String url,
    Uint8List fileBytes, {
    String? key,
    String? eTag,
    Duration maxAge = const Duration(days: 30),
    String fileExtension = 'file',
  }) => _run(
    CacheOperation.putFile,
    () => _manager.putFile(
      _safeUrl(url),
      redactCacheBytes(fileBytes),
      key: _safeKey(key, url),
      // ETags are durable cache metadata. Do not retain caller- or
      // server-supplied values because a credential can be used as one.
      eTag: null,
      maxAge: maxAge,
      fileExtension: 'file',
    ),
  );

  @override
  Future<file.File> putFileStream(
    String url,
    Stream<List<int>> source, {
    String? key,
    String? eTag,
    Duration maxAge = const Duration(days: 30),
    String fileExtension = 'file',
  }) => _run(
    CacheOperation.putFileStream,
    () => _manager.putFileStream(
      _safeUrl(url),
      _redactedSource(source),
      key: _safeKey(key, url),
      eTag: null,
      maxAge: maxAge,
      fileExtension: 'file',
    ),
  );

  @override
  Future<void> removeFile(String key) => _run(
    CacheOperation.removeFile,
    () => _manager.removeFile(_safeKey(key, key)),
  );

  Stream<List<int>> _redactedSource(Stream<List<int>> source) =>
      redactCacheStream(source);

  @override
  Future<void> emptyCache() =>
      _run(CacheOperation.emptyCache, _manager.emptyCache);

  @override
  // Not admitted: disposing a manager whose index cannot be secured must still
  // release it.
  Future<void> dispose() =>
      _run(CacheOperation.dispose, _manager.dispose, admit: false);
}

final AccountImageCacheManager plankaImageCacheManager =
    AccountImageCacheManager(lifecycle: accountCacheLifecycle);

/// Makes [path] owner-only before bytes are written to it. A missing file is
/// created empty at 0600; an existing one is only restricted, never truncated,
/// because an append-mode write keeps its bytes.
Future<void> _prepareOwnerOnlyFile(String path) async {
  final file = io.File(path);
  var created = false;
  final initialType = await FileSystemEntity.type(path, followLinks: false);
  if (initialType == FileSystemEntityType.notFound) {
    // The syscall helper returns false only for EEXIST. Every other failure,
    // including fchmod and close failures, must reach the cache write caller.
    created = await createCacheFileOwnerOnly(path);
  }
  // Validate an existing path before opening it, since append mode would
  // otherwise follow a symlink before the type check. A new file was created
  // exclusively above, so this call will not mistake it for an existing link.
  if (!created) await restrictCacheFile(path);

  io.RandomAccessFile? handle;
  Object? failure;
  StackTrace? failureStack;
  try {
    handle = await file.open(mode: io.FileMode.append);
    await restrictCacheFile(path);
  } catch (error, stackTrace) {
    failure = error;
    failureStack = stackTrace;
  }
  try {
    await handle?.close();
  } catch (error, stackTrace) {
    if (failure == null) {
      failure = error;
      failureStack = stackTrace;
    } else {
      logCacheFailure(
        'cache file close failed after owner-only setup',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }
  if (failure != null) {
    if (created) await _deleteNewEmptyCacheFile(file);
    Error.throwWithStackTrace(failure, failureStack ?? StackTrace.current);
  }
}

Future<void> _deleteNewEmptyCacheFile(io.File file) async {
  try {
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      return;
    }
    if (await file.length() != 0) return;
    await file.delete();
  } catch (error, stackTrace) {
    logCacheFailure(
      'new cache file not removed after owner-only setup failed at '
      '${redactDiagnostic(file.path)}',
      error: error,
      stackTrace: stackTrace,
    );
  }
}

class _LifecycleFile extends file.ForwardingFileSystemEntity<file.File, io.File>
    with file.ForwardingFile {
  _LifecycleFile(
    this._fileSystem,
    this._delegate,
    this._lifecycle,
    this._accountId,
    this._generation, {
    required this._directoryReady,
  });

  final file.FileSystem _fileSystem;
  final io.File _delegate;
  final AccountCacheLifecycle _lifecycle;
  final String _accountId;
  // Settles when the namespace holding this file is back. Writes await it
  // before preparing the file, so a failed restore is raised to the write.
  final Future<void> _directoryReady;
  final int _generation;

  @override
  file.FileSystem get fileSystem => _fileSystem;

  @override
  io.File get delegate => _delegate;

  @override
  _LifecycleFile wrap(io.File delegate) => _wrap(delegate);

  @override
  file.File wrapFile(io.File delegate) => _wrap(delegate);

  @override
  file.Directory wrapDirectory(io.Directory delegate) =>
      _fileSystem.directory(delegate.path);

  @override
  file.Link wrapLink(io.Link delegate) => _fileSystem.link(delegate.path);

  _LifecycleFile _wrap(io.File delegate) => _LifecycleFile(
    _fileSystem,
    delegate,
    _lifecycle,
    _accountId,
    _generation,
    directoryReady: _directoryReady,
  );

  /// Settles when [path] may be written: the namespace is back, and the file is
  /// owner-only. The write awaiting it reports a failure, so nothing is raised
  /// to the cache library's createFile.
  Future<void> _writeReady(String path) {
    if (!cachePermissionsApply) return _directoryReady;
    return _directoryReady.then<void>((_) => _prepareOwnerOnlyFile(path));
  }

  AccountCacheLease _acquire() =>
      _lifecycle.acquire(_accountId, generation: _generation);

  Future<T> _withLease<T>(Future<T> Function() operation) async {
    final lease = _acquire();
    try {
      final result = await operation();
      lease.ensureOpen();
      return result;
    } finally {
      lease.release();
    }
  }

  void _withLeaseSync(void Function() operation) {
    final lease = _acquire();
    try {
      operation();
      lease.ensureOpen();
    } finally {
      lease.release();
    }
  }

  @override
  Future<file.File> create({bool recursive = false, bool exclusive = false}) =>
      _withLease(
        () async => wrap(
          await delegate.create(recursive: recursive, exclusive: exclusive),
        ),
      );

  @override
  void createSync({bool recursive = false, bool exclusive = false}) {
    _withLeaseSync(() {
      delegate.createSync(recursive: recursive, exclusive: exclusive);
    });
  }

  @override
  Future<file.File> copy(String newPath) =>
      _withLease(() async => wrap(await delegate.copy(newPath)));

  @override
  file.File copySync(String newPath) =>
      _withLeaseSyncResult(() => wrap(delegate.copySync(newPath)));

  @override
  Future<file.File> rename(String newPath) =>
      _withLease(() async => wrap(await delegate.rename(newPath)));

  @override
  file.File renameSync(String newPath) =>
      _withLeaseSyncResult(() => wrap(delegate.renameSync(newPath)));

  @override
  Future<file.File> delete({bool recursive = false}) => _withLease(
    () async => wrap(await delegate.delete(recursive: recursive) as io.File),
  );

  @override
  void deleteSync({bool recursive = false}) {
    _withLeaseSync(() {
      delegate.deleteSync(recursive: recursive);
    });
  }

  T _withLeaseSyncResult<T>(T Function() operation) {
    final lease = _acquire();
    try {
      final result = operation();
      lease.ensureOpen();
      return result;
    } finally {
      lease.release();
    }
  }

  @override
  io.IOSink openWrite({
    io.FileMode mode = io.FileMode.write,
    Encoding encoding = utf8,
  }) {
    final lease = _acquire();
    try {
      final path = delegate.path;
      // The file is owner-only before its first byte. A stream that fails
      // after one chunk never reaches close, so restricting only on close would
      // leave the partial download at the default mode.
      final ready = _writeReady(path);
      // Settled here too, so a failure that no write awaits is not unhandled.
      unawaited(
        ready.then<void>(
          (_) {},
          onError: (Object error, StackTrace stackTrace) {
            logCacheFailure(
              'cache file permissions not set',
              error: error,
              stackTrace: stackTrace,
            );
          },
        ),
      );
      final consumer = _LifecycleSinkConsumer(
        () => delegate.openWrite(mode: mode, encoding: encoding),
        lease,
        _lifecycle.removalTimeout,
        afterClose: () => restrictCacheFile(path),
        ready: ready,
      );
      final guarded = io.IOSink(consumer, encoding: encoding);
      consumer.attach(guarded);
      return guarded;
    } catch (_) {
      lease.release();
      rethrow;
    }
  }

  @override
  Future<file.File> writeAsBytes(
    List<int> bytes, {
    io.FileMode mode = io.FileMode.write,
    bool flush = false,
  }) => _withLease(() async {
    // Owner-only before the first byte, as openWrite does. A chmod that fails
    // after the bytes are written would leave a populated file at the default
    // mode, and the namespace marker never sweeps it again.
    await _writeReady(delegate.path);
    final written = await delegate.writeAsBytes(
      bytes,
      mode: mode,
      flush: flush,
    );
    await restrictCacheFile(written.path);
    return wrap(written);
  });

  @override
  void writeAsBytesSync(
    List<int> bytes, {
    io.FileMode mode = io.FileMode.write,
    bool flush = false,
  }) {
    _withLeaseSync(() {
      _refuseUnrestrictedSyncWrite();
      delegate.writeAsBytesSync(bytes, mode: mode, flush: flush);
    });
  }

  @override
  Future<file.File> writeAsString(
    String contents, {
    io.FileMode mode = io.FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) => _withLease(() async {
    await _writeReady(delegate.path);
    return wrap(
      await delegate.writeAsString(
        contents,
        mode: mode,
        encoding: encoding,
        flush: flush,
      ),
    );
  });

  @override
  void writeAsStringSync(
    String contents, {
    io.FileMode mode = io.FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) {
    _withLeaseSync(() {
      _refuseUnrestrictedSyncWrite();
      delegate.writeAsStringSync(
        contents,
        mode: mode,
        encoding: encoding,
        flush: flush,
      );
    });
  }
}

/// Synchronous writes cannot wait for the owner-only setup that the async
/// writers run first, so on platforms that restrict caches they fail rather
/// than leave a populated file at the default mode.
void _refuseUnrestrictedSyncWrite() {
  if (!cachePermissionsApply) return;
  throw CachePermissionFailure(
    'Synchronous cache writes cannot be owner-only; use the async writer',
  );
}

sealed class _LifecycleSinkState {
  const _LifecycleSinkState();
}

final class _LifecycleSinkUnopened extends _LifecycleSinkState {
  const _LifecycleSinkUnopened();
}

final class _LifecycleSinkOpening extends _LifecycleSinkState {
  const _LifecycleSinkOpening(this.future);

  final Future<io.IOSink> future;
}

final class _LifecycleSinkOpen extends _LifecycleSinkState {
  const _LifecycleSinkOpen(this.sink);

  final io.IOSink sink;
}

final class _LifecycleSinkReleased extends _LifecycleSinkState {
  const _LifecycleSinkReleased();
}

class _LifecycleSinkConsumer implements StreamConsumer<List<int>> {
  _LifecycleSinkConsumer(
    this._openDelegate,
    this._lease,
    this._removalTimeout, {
    this.afterClose,
    required this.ready,
  });

  // Opens the file only after setup has succeeded. A failed setup never opens
  // the descriptor, so there is nothing to close and the lease is released.
  final io.IOSink Function() _openDelegate;
  _LifecycleSinkState _state = const _LifecycleSinkUnopened();
  final AccountCacheLease _lease;
  final Duration _removalTimeout;
  // Runs after a successful close, for example to restrict the written file.
  final Future<void> Function()? afterClose;
  // Settles before the first byte is written or the sink is closed, so the
  // file exists owner-only first. A failure is raised to the writer.
  final Future<void> ready;
  Future<void>? _active;

  void attach(io.IOSink owner) {
    unawaited(
      owner.done.then<void>(
        (_) => _releaseAfterDelegateDone(),
        onError: (Object error, StackTrace stackTrace) {
          // The writer normally receives this error too. Log it here as well,
          // so a write that nobody awaits still leaves a record.
          logCacheFailure(
            'cache write did not settle',
            error: error,
            stackTrace: stackTrace,
          );
          return _releaseAfterDelegateDone();
        },
      ),
    );
    _lease.onRemoval(_closeForRemoval);
  }

  Future<io.IOSink> _sink() {
    final state = _state;
    switch (state) {
      case _LifecycleSinkOpen(:final sink):
        return Future.value(sink);
      case _LifecycleSinkOpening(:final future):
        return future;
      case _LifecycleSinkReleased():
        return Future.error(AccountCacheClosedException());
      case _LifecycleSinkUnopened():
        final attempt = ready.then<io.IOSink>((_) {
          // Removal can start while owner-only setup runs. Check both the
          // consumer state and lease before opening into a purged namespace.
          if (_state is _LifecycleSinkReleased) {
            throw AccountCacheClosedException();
          }
          _lease.ensureOpen();
          final io.IOSink sink;
          try {
            sink = _openDelegate();
          } catch (error, stackTrace) {
            _logDelegateFailure(error, stackTrace);
            rethrow;
          }
          _state = _LifecycleSinkOpen(sink);
          return sink;
        });
        _state = _LifecycleSinkOpening(attempt);
        return attempt;
    }
  }

  Future<void> _releaseAfterDelegateDone() async {
    final state = _state;
    if (state case _LifecycleSinkOpening(:final future)) {
      io.IOSink? sink;
      try {
        sink = await future;
      } catch (error, stackTrace) {
        // Keep failures visible even when the owner sink is the only observer.
        _logDelegateFailure(error, stackTrace);
      }
      if (sink != null && _state is _LifecycleSinkOpen) {
        try {
          await sink.done;
        } catch (error, stackTrace) {
          _logDelegateFailure(error, stackTrace);
        }
      }
    } else if (state case _LifecycleSinkOpen(:final sink)) {
      try {
        await sink.done;
      } catch (error, stackTrace) {
        _logDelegateFailure(error, stackTrace);
      }
    }
    _release();
  }

  void _logDelegateFailure(Object error, StackTrace stackTrace) {
    // The delegate has still settled. The failure is logged here, because the
    // owner sink may not have been awaited by anyone.
    logCacheFailure(
      'cache delegate reported a failed write',
      error: error,
      stackTrace: stackTrace,
    );
  }

  void _release() {
    if (_state is _LifecycleSinkReleased) return;
    _state = const _LifecycleSinkReleased();
    _lease.release();
  }

  @override
  Future<void> addStream(Stream<List<int>> stream) {
    final operation = _addStream(stream);
    _active = operation;
    return operation.whenComplete(() {
      if (identical(_active, operation)) _active = null;
    });
  }

  Future<void> _addStream(Stream<List<int>> stream) async {
    final io.IOSink sink;
    try {
      sink = await _sink();
    } catch (_) {
      // Nothing was opened. The writer gets the error, and the pipe does not
      // close this consumer after a failed add, so the lease is released here.
      _release();
      rethrow;
    }
    await sink.addStream(
      stream.map((chunk) {
        _lease.ensureOpen();
        return chunk;
      }),
    );
    _lease.ensureOpen();
  }

  @override
  Future<void> close() async {
    try {
      final sink = await _sink();
      await sink.close();
      _lease.ensureOpen();
      await afterClose?.call();
    } finally {
      _release();
    }
  }

  Future<void> _closeForRemoval() async {
    final active = _active;
    if (active != null) {
      try {
        await active.timeout(_removalTimeout);
      } on TimeoutException {
        _lease.reportRemovalFailure();
        // The bounded removal attempt has failed, but the sink lease remains
        // until this admitted operation settles and the delegate is closed.
        unawaited(_finishAfterActive(active));
        return;
      } catch (error, stackTrace) {
        // The underlying add/flush operation has settled with an error. Its
        // future is the quiescence proof, so close the sink before releasing.
        logCacheFailure(
          'cache write failed before removal',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }
    await _closeDelegateForRemoval();
  }

  Future<void> _finishAfterActive(Future<void> active) async {
    try {
      await active;
    } catch (error, stackTrace) {
      // A failed write is settled; the delegate still needs closing before
      // this lease can be released. Nothing else would record it.
      logCacheFailure(
        'cache write failed after removal timed out',
        error: error,
        stackTrace: stackTrace,
      );
    }
    await _closeDelegateForRemoval();
  }

  Future<void> _closeDelegateForRemoval() async {
    final state = _state;
    if (state is _LifecycleSinkReleased) return;
    if (state is _LifecycleSinkUnopened) {
      // Nothing was opened, so there is no descriptor to close. The owner-only
      // setup may still be creating the file, so let it settle before the lease
      // that guards the namespace is released.
      try {
        await ready;
      } catch (_) {
        // The setup failure is logged where it was raised. Nothing was opened.
      }
      if (_state is! _LifecycleSinkUnopened) {
        await _closeDelegateForRemoval();
        return;
      }
      _release();
      return;
    }
    final io.IOSink delegate;
    try {
      delegate = switch (state) {
        _LifecycleSinkOpening(:final future) => await future,
        _LifecycleSinkOpen(:final sink) => sink,
        _ => throw StateError('Cache file sink state changed during removal'),
      };
    } catch (error, stackTrace) {
      // The open failed before the file was opened, so there is no descriptor.
      if (error is! AccountCacheClosedException) {
        logCacheFailure(
          'cache file open failed during removal',
          error: error,
          stackTrace: stackTrace,
        );
      }
      _release();
      return;
    }
    try {
      await delegate.close();
    } catch (error, stackTrace) {
      // A sink can report the close error through either close() or done. The
      // latter is the quiescence proof; do not release until it settles.
      logCacheFailure(
        'cache file close failed during removal',
        error: error,
        stackTrace: stackTrace,
      );
      try {
        await delegate.done.timeout(_removalTimeout);
      } on TimeoutException {
        _lease.reportRemovalFailure();
        return;
      } catch (doneError, doneStack) {
        // An errored done future still proves that the delegate is settled.
        logCacheFailure(
          'cache file reported a failed close',
          error: doneError,
          stackTrace: doneStack,
        );
      }
    }
    _release();
  }
}

class _AccountImageCacheLocation {
  _AccountImageCacheLocation(this._resolve);

  final Future<CacheSupportLocation> Function() _resolve;
  CacheSupportLocation? _location;
  Future<CacheSupportLocation>? _resolving;

  Future<CacheSupportLocation> _get() async {
    final resolved = _location;
    if (resolved != null) return resolved;
    final existing = _resolving;
    if (existing != null) return existing;
    final attempt = _resolve();
    _resolving = attempt;
    try {
      final location = await attempt;
      _location = location;
      return location;
    } finally {
      if (identical(_resolving, attempt)) _resolving = null;
    }
  }

  Future<Directory> resolve() async => (await _get()).prepare();

  Future<Directory> prepare() => resolve();
}

/// A namespace handle returned after its directory has been prepared.
final class _CacheNamespace {
  _CacheNamespace(this._directory);

  final file.Directory _directory;

  Future<bool> exists() => _directory.exists();

  _CacheDeleteNamespace forDeletion() => _CacheDeleteNamespace(_directory);
}

/// A purge handle exposes deletion operations without a writer or open method.
final class _CacheDeleteNamespace {
  _CacheDeleteNamespace(this._directory);

  final file.Directory _directory;

  String get path => _directory.path;

  Future<bool> exists() => _directory.exists();

  Future<void> delete({bool recursive = false}) async {
    await _directory.delete(recursive: recursive);
  }

  _CacheDeleteTarget childFileForDeletion(String name) =>
      _CacheDeleteTarget(_directory.childFile(_safeRelativePath(name)));

  Stream<_CacheDeleteTarget> filesForDeletion({
    bool recursive = false,
    bool followLinks = false,
  }) async* {
    await for (final entry in _directory.list(
      recursive: recursive,
      followLinks: followLinks,
    )) {
      if (entry is file.File) yield _CacheDeleteTarget(entry);
    }
  }
}

/// A deletion handle exposes no operation that can create or write a file.
final class _CacheDeleteTarget {
  _CacheDeleteTarget(this._target);

  final file.File _target;

  String get path => _target.path;

  Future<bool> exists() => _target.exists();

  Future<void> delete() async {
    await _target.delete();
  }
}

class _AccountDirectoryFileSystem implements FileSystem {
  _AccountDirectoryFileSystem({
    required this._fileSystem,
    required this._location,
    required this._namespace,
    required this._accountId,
    required this._lifecycle,
    required this._generation,
  });

  final file.FileSystem _fileSystem;
  final _AccountImageCacheLocation _location;
  final String _namespace;
  Future<_CacheNamespace>? _prepared;
  final String _accountId;
  final AccountCacheLifecycle _lifecycle;
  final int _generation;

  /// Makes the namespace directory ready. Failed setup is discarded so a later
  /// request can retry. Account removal can still use existing paths through
  /// [prepareExisting].
  Future<_CacheNamespace> prepare() async {
    var existing = _prepared;
    if (existing != null) {
      try {
        final prepared = await existing;
        if (await prepared.exists()) return prepared;
        _clearTransientPreparation(existing);
      } catch (_) {
        _clearTransientPreparation(existing);
        rethrow;
      }
    }
    existing = _prepared;
    if (existing != null) return existing;
    final attempt = AccountImageCacheManager._accountDirectory(
      _namespace,
      _location,
      _fileSystem,
    );
    _prepared = attempt;
    unawaited(attempt.then<void>((_) {}, onError: (Object _, StackTrace _) {}));
    try {
      return await attempt;
    } catch (_) {
      _clearTransientPreparation(attempt);
      rethrow;
    }
  }

  void _clearTransientPreparation(Future<_CacheNamespace> attempt) {
    if (identical(_prepared, attempt)) _prepared = null;
  }

  void _clearPreparationAfterPurge() {
    _prepared = null;
  }

  Future<_CacheDeleteNamespace?> prepareExisting() async {
    final existing = _prepared;
    var preparationFailed = false;
    if (existing != null) {
      _CacheNamespace? namespace;
      try {
        namespace = await existing;
      } catch (error, stackTrace) {
        logCacheFailure(
          'image cache namespace preparation failed before removal',
          error: error,
          stackTrace: stackTrace,
        );
        preparationFailed = true;
      }
      if (namespace != null && await namespace.exists()) {
        return namespace.forDeletion();
      }
    }
    final base = await _location.resolve();
    final directory = _fileSystem.directory(p.join(base.path, _namespace));
    if (!await directory.exists()) return null;
    if (preparationFailed) return _CacheDeleteNamespace(directory);
    final processPreparation = _imageNamespacePreparations[directory.path];
    if (processPreparation != null) {
      try {
        final namespace = await processPreparation;
        if (await namespace.exists()) return namespace.forDeletion();
      } catch (error, stackTrace) {
        logCacheFailure(
          'image cache process preparation failed before removal',
          error: error,
          stackTrace: stackTrace,
        );
        return _CacheDeleteNamespace(directory);
      }
    }
    return (await prepare()).forDeletion();
  }

  @override
  Future<file.File> createFile(String name) async {
    final safeName = _safeRelativePath(name);
    var canCreateDirectory = true;
    try {
      final lease = _lifecycle.acquire(_accountId, generation: _generation);
      lease.release();
    } on AccountCacheClosedException {
      // Cache Manager calls createFile outside its save try/catch. Return a
      // guarded handle for a closed generation so openWrite reports the
      // rejection inside that catch instead of leaking an async error.
      canCreateDirectory = false;
    }
    // Cache Manager awaits createFile outside its save try/catch, so path errors
    // must be reported by the returned file's write readiness. Preparing the
    // namespace is likewise reported by the write that awaits it. A closed
    // generation only resolves the path. Preparing it would recreate a
    // namespace that removal has purged, with owner-only setup in it.
    final io.File target;
    try {
      _TrackedCacheOperation.current?.checkFileAccess();
      final base = await _location.resolve();
      if (cachePermissionsApply) await restrictCacheDirectory(base.path);
      final directory = _fileSystem.directory(p.join(base.path, _namespace));
      target = directory.childFile(safeName) as io.File;
      if (cachePermissionsApply) {
        final namespaceType = await FileSystemEntity.type(
          directory.path,
          followLinks: false,
        );
        if (namespaceType == FileSystemEntityType.directory) {
          await restrictCacheDirectory(directory.path);
        } else if (namespaceType != FileSystemEntityType.notFound) {
          throw CachePermissionFailure(
            'Image cache namespace is not a directory at '
            '${redactDiagnostic(directory.path)}',
          );
        }
        final targetType = await FileSystemEntity.type(
          target.path,
          followLinks: false,
        );
        if (targetType != FileSystemEntityType.notFound) {
          await restrictCacheFile(target.path);
        }
      }
    } catch (error, stackTrace) {
      // Cache Manager can use the returned handle for reads, existence checks,
      // and deletion as well as writes. Never give it a process-relative path
      // when the private namespace could not be resolved.
      final failure = error is CachePermissionException
          ? error
          : CachePermissionFailure(
              'Cache namespace directory could not be resolved',
              cause: RedactedCacheCause(error, stackTrace),
            );
      _TrackedCacheOperation.current?.fileFailure ??= failure;
      logCacheFailure(
        'cache namespace directory resolution failed',
        error: error,
        stackTrace: stackTrace,
      );
      final directoryReady = Future<void>.error(failure, stackTrace);
      unawaited(
        directoryReady.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
      );
      // No resolved namespace path exists. Reads and deletes are admitted
      // before reaching the manager, and failed readiness rejects writes. The
      // empty delegate cannot target a process-relative path if a gate is
      // bypassed.
      return _LifecycleFile(
        _fileSystem,
        io.File(''),
        _lifecycle,
        _accountId,
        _generation,
        directoryReady: directoryReady,
      );
    }
    final directoryReady = canCreateDirectory
        ? _ensureDirectory()
        : Future<void>.error(AccountCacheClosedException());
    unawaited(
      directoryReady.then<void>(
        (_) {},
        onError: (Object error, StackTrace stackTrace) {
          if (error is! AccountCacheClosedException) {
            logCacheFailure(
              'cache namespace not restored',
              error: error,
              stackTrace: stackTrace,
            );
          }
        },
      ),
    );
    return _LifecycleFile(
      _fileSystem,
      target,
      _lifecycle,
      _accountId,
      _generation,
      directoryReady: directoryReady,
    );
  }

  /// Prepares the namespace and recreates it if the OS removed it after it was
  /// prepared, for example by clearing a temporary directory. Recreating it goes
  /// through [prepare], so the new directory is restricted. It is never created
  /// directly here: this check can run after the namespace was removed again, and
  /// a direct create would then make it at the default mode.
  Future<void> _ensureDirectory() async {
    await prepare();
  }
}

/// Prevents cache metadata from escaping the configured cache directory via a
/// crafted relative path. The third-party cache manager treats this value as a
/// path, so validate it before delegating on every supported platform.
class _SafeFileSystem implements FileSystem {
  _SafeFileSystem(this._delegate);

  final FileSystem _delegate;

  @override
  Future<file.File> createFile(String name) =>
      _delegate.createFile(_safeRelativePath(name));
}

FileSystem _rawFileSystem(FileSystem fileSystem) =>
    fileSystem is _SafeFileSystem ? fileSystem._delegate : fileSystem;

String _safeRelativePath(String name) {
  final normalized = p.normalize(name);
  if (p.isAbsolute(name) ||
      normalized == '..' ||
      normalized.startsWith('..${p.separator}')) {
    throw ArgumentError.value(name, 'relativePath');
  }
  return normalized;
}

/// The `Authorization` header value for token auth. Single source for the REST
/// interceptor, the accept-terms call, and the socket handshake.
String bearerAuth(String token) {
  registerSecret(token);
  return 'Bearer $token';
}

class PlankaApi {
  /// A self-hosted Planka over a home network or VPN can accept the TCP
  /// handshake and then never send a byte; an unbounded client sits there
  /// forever, and on the login screen that is a spinner with no way back.
  /// Every request through this client therefore gets a finite connect bound.
  static const Duration connectTimeout = Duration(seconds: 10);

  /// The receive bound is an *idle* bound, not a total transfer deadline: it
  /// fires only when no bytes arrive for the whole window, so a large
  /// attachment over a poor connection that keeps making progress survives.
  static const Duration receiveTimeout = Duration(seconds: 10);

  final String serverUrl;
  String? token;
  late final Dio dio;

  /// Called once per 401 on an authenticated request (session expiry).
  final void Function()? onUnauthorized;

  PlankaApi(this.serverUrl, this.token, {this.onUnauthorized}) {
    registerSecret(token);
    dio = Dio(
      BaseOptions(
        baseUrl: '$serverUrl/api',
        connectTimeout: connectTimeout,
        receiveTimeout: receiveTimeout,
      ),
    );
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          final t = token;
          if (t != null) options.headers['Authorization'] = bearerAuth(t);
          handler.next(options);
        },
      ),
    );
  }

  Future<String> login(String emailOrUsername, String password) async {
    final res = await _request(
      () => dio.post<Map<String, dynamic>>(
        '/access-tokens',
        data: {'emailOrUsername': emailOrUsername, 'password': password},
      ),
    );
    // A fresh server answers this with 403 {step:accept-terms} — surfaced as
    // TermsRequiredException from _request, so we never reach here in that case.
    final item = res['item'];
    if (item is! String) {
      throw ApiException(null, 'Unexpected login response');
    }
    token = item;
    registerSecret(item);
    return item;
  }

  /// Accept the server's Terms of Service using the [pendingToken] from a
  /// [TermsRequiredException]. The accept-terms endpoint returns a real access
  /// token, which this stores and returns — no re-login needed.
  Future<String> acceptTerms(String pendingToken) async {
    registerSecret(pendingToken);
    final opts = Options(headers: {'Authorization': bearerAuth(pendingToken)});
    final terms = await _request(
      () => dio.get<Map<String, dynamic>>('/terms', options: opts),
    );
    final signature = (terms['item'] as Map?)?['signature'];
    if (signature is! String) {
      throw ApiException(null, 'Unexpected terms response');
    }
    final res = await _request(
      () => dio.post<Map<String, dynamic>>(
        '/access-tokens/accept-terms',
        data: {'pendingToken': pendingToken, 'signature': signature},
      ),
    );
    final item = res['item'];
    // Same rule as verifyTotp: a server echoing the pending token back as the
    // access token would have signIn persist the pending token as the account
    // credential. Both continuation steps refuse it.
    if (item is! String || item == pendingToken) {
      throw ApiException(null, 'Unexpected accept-terms response');
    }
    token = item;
    registerSecret(item);
    return item;
  }

  /// Completes a two-factor login. [code] is a TOTP code or a recovery code —
  /// the server decides which it accepted, so nothing here may judge its shape.
  ///
  /// [pendingToken] is passed per call and is never assigned to [token]: only
  /// the real access token this returns is, so no response shape can leave the
  /// pending token sitting in the field that [CurrentAccountNotifier.signIn]
  /// persists.
  ///
  /// Deliberately bypasses [_request]: the server's 401/403 distinction has to
  /// survive to the caller, and neither the server's `message` nor the pending
  /// token may reach a user-visible string.
  Future<String> verifyTotp(String pendingToken, String code) async {
    registerSecret(pendingToken);
    final Response<Map<String, dynamic>> res;
    try {
      res = await dio.post<Map<String, dynamic>>(
        '/access-tokens/verify-totp',
        data: {'pendingToken': pendingToken, 'code': code},
      );
    } on DioException catch (e) {
      switch (e.response?.statusCode) {
        case 403:
          throw TotpCodeRejectedException();
        case 401:
          // Not onUnauthorized: there is no session to expire yet, so this must
          // never be mistaken for the signed-in session dying.
          throw TotpPendingTokenExpiredException();
      }
      // e.message describes the transport, never the response body — the body
      // could echo the pending token straight into a snackbar.
      throw ApiException(e.response?.statusCode, e.message ?? 'Request failed');
    }
    final item = (res.data ?? const {})['item'];
    // Refusing an item equal to the pending token is what makes ruling 1 total:
    // a server that echoes it back would otherwise have signIn persist the
    // pending token itself as the account credential.
    if (item is! String || item == pendingToken) {
      throw ApiException(null, 'Unexpected verify-totp response');
    }
    token = item;
    registerSecret(item);
    return item;
  }

  Future<void> logout() async {
    await _request(() => dio.delete<Map<String, dynamic>>('/access-tokens/me'));
    token = null;
  }

  Future<Envelope> get(String path, {Map<String, dynamic>? query}) async =>
      Envelope.parse(
        await _request(
          () => dio.get<Map<String, dynamic>>(path, queryParameters: query),
        ),
      );

  Future<Envelope> post(String path, Object? body) async => Envelope.parse(
    await _request(() => dio.post<Map<String, dynamic>>(path, data: body)),
  );

  Future<Envelope> patch(String path, Object? body) async => Envelope.parse(
    await _request(() => dio.patch<Map<String, dynamic>>(path, data: body)),
  );

  Future<Envelope> delete(String path) async => Envelope.parse(
    await _request(() => dio.delete<Map<String, dynamic>>(path)),
  );

  /// Downloads a server file (attachment download endpoint — root-level, not
  /// under /api, and cookie-authenticated like images) to [savePath].
  Future<void> download(String urlPath, String savePath) async {
    final t = token;
    if (t == null) throw ApiException(401, 'Not signed in');
    final url = '$serverUrl$urlPath';
    final headers = imageAuthHeaders(t, serverUrl: serverUrl, imageUrl: url);
    if (headers == null) {
      throw ApiException(null, 'Invalid download URL');
    }
    try {
      await dio.download(
        url,
        savePath,
        options: Options(headers: headers, followRedirects: false),
      );
    } on DioException catch (e) {
      // Same session-expiry handling as _request: 401 with a token means the
      // session died, so kick off the re-login flow.
      if (e.response?.statusCode == 401) onUnauthorized?.call();
      throw ApiException(
        e.response?.statusCode,
        e.message ?? 'Download failed',
      );
    }
  }

  Future<Map<String, dynamic>> _request(
    Future<Response<Map<String, dynamic>>> Function() send,
  ) async {
    try {
      final res = await send();
      return res.data ?? const {};
    } on DioException catch (e) {
      final data = e.response?.data;
      // Login answers 403 {step, pendingToken} when it needs one more thing
      // before issuing a token: a fresh server wants its terms accepted, a 2FA
      // account wants a code. Neither is a failure — the caller continues.
      //
      // The status gate matters: without it any error carrying a `step` field
      // is read as a continuation, so a 401 that really means the session
      // expired would raise one of these instead of reaching onUnauthorized
      // below, and the session-expiry landing would never fire.
      if (e.response?.statusCode == 403 && data is Map) {
        final pendingToken = data['pendingToken'];
        if (pendingToken is String) {
          switch (data['step']) {
            case 'accept-terms':
              throw TermsRequiredException(pendingToken);
            case 'verify-totp':
              throw TotpRequiredException(pendingToken);
          }
        }
      }
      final message = data is Map && data['message'] is String
          ? data['message'] as String
          : e.message ?? 'Request failed';
      // 401 with a token = expired session; 401 without = bad credentials.
      if (e.response?.statusCode == 401 && token != null) {
        onUnauthorized?.call();
      }
      throw ApiException(e.response?.statusCode, message);
    }
  }
}
