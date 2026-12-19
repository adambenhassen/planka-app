import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../api/envelope.dart';
import '../cache_lifecycle.dart';
import '../cache_log.dart';
import '../cache_permissions.dart';
import '../cache_purge.dart';
import '../security_redaction.dart';

final envelopeCacheProvider = Provider<EnvelopeCache>(
  (_) => EnvelopeCache(lifecycle: accountCacheLifecycle),
);

const _iosBackupChannel = MethodChannel('app.planka/envelope_cache_backup');

/// Prefix of the marker, written beside a bucket, that records the bucket as
/// restricted. A bucket without it may hold entries a failed restriction left
/// at the default mode, so its whole tree is restricted before it is used.
/// Offline read cache: the last successful response envelope per key, stored
/// as a JSON file. Keys must include the account id so accounts on different
/// servers never see each other's data.
/// ponytail: plain JSON files, no expiry — stale data beats a blank screen,
/// and every online fetch overwrites it; move to a real DB if boards get huge.
class EnvelopeCache {
  EnvelopeCache({Directory? directory, AccountCacheLifecycle? lifecycle})
    : _override = directory,
      _lifecycle = lifecycle ?? AccountCacheLifecycle();

  final Directory? _override;
  final AccountCacheLifecycle _lifecycle;
  final Map<String, int> _replacementGenerations = {};
  final Map<String, Future<void>> _keyOperationTails = {};
  final Set<String> _restrictedRoots = {};
  final Set<String> _reportedRootSweepFailures = {};
  // Bucket preparations in progress. Concurrent first writes share one walk.
  final Map<String, Future<void>> _bucketPreparations = {};
  // Account buckets this instance has created or verified owner-only. A purge
  // removes its bucket and forgets it here, so the next write checks it again.
  final Set<String> _preparedBuckets = {};
  Future<void> _directoryCreations = Future<void>.value();

  Future<File> _file(String key, {bool requireBackupExclusion = false}) async {
    final bucket = _bucketForKey(key);
    final dir = await _cacheDirectory(
      'envelope_cache',
      child: bucket,
      requireBackupExclusion: requireBackupExclusion,
    );
    // A digest is intentionally one-way: account URLs, user IDs, and any
    // accidental credential in a caller-provided key never become metadata.
    final safe = sha256.convert(utf8.encode(key));
    return File('${dir.path}/$safe.json');
  }

  Future<File> _invalidationFile(String key) async {
    final dir = await _cacheDirectory(
      'envelope_cache_invalidations',
      child: _bucketForKey(key),
    );
    final safe = sha256.convert(utf8.encode(key));
    return File('${dir.path}/$safe.invalidated');
  }

  Future<File> _deletionIntentFile(String key) async {
    final dir = await _cacheDirectory(
      'envelope_cache_delete_intents',
      child: _bucketForKey(key),
    );
    final safe = sha256.convert(utf8.encode(key));
    return File('${dir.path}/$safe.pending');
  }

  Future<File> _failClosedFile(String key) async {
    final dir = await _cacheDirectory(
      'envelope_cache_fail_closed',
      child: _bucketForKey(key),
    );
    final safe = sha256.convert(utf8.encode(key));
    return File('${dir.path}/$safe.failed');
  }

  /// The base directory, created and restricted once. Every root under it
  /// shares that preparation, so a warm read does not repeat it for each root.
  /// A failed base setup can be retried; shared migration failures use the
  /// process-wide memo in the support-location resolver.
  Future<Directory>? _preparedBase;

  Future<Directory> _baseDirectory() async {
    final prepared = _preparedBase;
    if (prepared != null) {
      try {
        final base = await prepared;
        // The OS can clear the base, so a prepared base is checked on every
        // access. Do not follow a replacement symlink into an unprotected path.
        if (await _realDirectoryExists(base)) return base;
      } catch (error, stackTrace) {
        logCacheFailure(
          'envelope cache base check failed',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }
    final attempt = _prepareBase();
    _preparedBase = attempt;
    try {
      return await attempt;
    } catch (_) {
      if (identical(_preparedBase, attempt)) _preparedBase = null;
      rethrow;
    }
  }

  Future<Directory> _prepareBase() async {
    final base = _override ?? await prepareCacheSupportDirectory();
    if (!await _realDirectoryExists(base)) {
      // The base is created here at the default mode unless restricted first,
      // so the board cache does not depend on the image cache having run.
      await base.create(recursive: true);
    }
    if (!await _realDirectoryExists(base)) {
      throw FileSystemException(
        'Envelope cache base was not created',
        base.path,
      );
    }
    await restrictCacheDirectory(base.path);
    return base;
  }

  Future<bool> _realDirectoryExists(Directory directory) async {
    final type = await FileSystemEntity.type(
      directory.path,
      followLinks: false,
    );
    if (type == FileSystemEntityType.notFound) return false;
    if (type == FileSystemEntityType.directory) return true;
    throw FileSystemException(
      'Envelope cache path is not a real directory',
      directory.path,
    );
  }

  Future<void> _createDirectChildDirectory(Directory directory) async {
    try {
      await directory.create();
    } on FileSystemException {
      // Another process may have created the real directory after the type
      // check. Accept that race, but never accept a link at the path.
      if (!await _realDirectoryExists(directory)) rethrow;
    }
  }

  Future<Directory> _cacheDirectory(
    String name, {
    String? child,
    bool requireBackupExclusion = false,
  }) async {
    final base = await _baseDirectory();
    final root = Directory('${base.path}/$name');
    final rootExisted = await _realDirectoryExists(root);
    if (!rootExisted) {
      await _createDirectChildDirectory(root);
      if (!await _realDirectoryExists(root)) {
        throw FileSystemException(
          'Envelope cache root was not created',
          root.path,
        );
      }
      await restrictCacheDirectory(root.path);
    }
    if (!_restrictedRoots.contains(root.path)) await _sweepRoot(root);
    if (!await _realDirectoryExists(root)) {
      throw FileSystemException(
        'Envelope cache root is missing',
        root.path,
      );
    }
    if (!await _excludeFromBackup(root) && requireBackupExclusion) {
      throw StateError('Cache backup exclusion failed');
    }
    if (child == null) return root;

    final directory = Directory('${root.path}/$child');
    await _createRestrictedDirectory(directory);
    if (!await _realDirectoryExists(directory)) {
      throw FileSystemException(
        'Envelope cache account bucket is missing',
        directory.path,
      );
    }
    if (!await _excludeFromBackup(directory) && requireBackupExclusion) {
      throw StateError('Cache backup exclusion failed');
    }
    return directory;
  }

  /// Forgets the preparation of every root's bucket named [accountBucket]. The
  /// buckets share one name under each root, so no root has to be listed here.
  void _forgetPreparedBuckets(String accountBucket) {
    _preparedBuckets.removeWhere((path) => p.basename(path) == accountBucket);
  }

  /// Creates an account bucket owner-only. A bucket that this call creates is
  /// removed again when its restriction fails, so the next write creates it
  /// and retries the chmod. Otherwise a bucket left at the default mode would
  /// look finished to every later write and every later launch, because an
  /// existing bucket is not restricted again. Only first-time creation is
  /// serialized, so no other write can use a bucket that is about to be
  /// removed; a bucket already prepared here is not queued behind others.
  Future<void> _createRestrictedDirectory(Directory directory) async {
    if (_preparedBuckets.contains(directory.path)) {
      if (await _realDirectoryExists(directory)) return;
      _preparedBuckets.remove(directory.path);
    }
    final inFlight = _bucketPreparations[directory.path];
    if (inFlight != null) return inFlight;
    final creation = _directoryCreations.then((_) async {
      final marker = _bucketMarker(directory);
      if (await _realDirectoryExists(directory)) {
        // A marked bucket was restricted when it was prepared, so it is not
        // walked again. An unmarked one may hold entries that a failed
        // restriction left at the default mode, so its tree is restricted.
        if (cachePermissionsApply && !await marker.exists()) {
          await restrictCacheTree(directory.path);
          await writeCacheFile(marker, '');
        }
        if (!await _realDirectoryExists(directory)) {
          throw FileSystemException(
            'Envelope cache account bucket is missing',
            directory.path,
          );
        }
        _preparedBuckets.add(directory.path);
        return;
      }
      // A marker left by a bucket that was since removed must not vouch for
      // this one, so it is removed before the bucket is created again.
      if (cachePermissionsApply && await marker.exists()) {
        await marker.delete();
      }
      await _createDirectChildDirectory(directory);
      if (!await _realDirectoryExists(directory)) {
        throw FileSystemException(
          'Envelope cache account bucket was not created',
          directory.path,
        );
      }
      try {
        await restrictCacheDirectory(directory.path);
        if (cachePermissionsApply) await writeCacheFile(marker, '');
      } catch (_) {
        // delete() only removes an empty directory, so this removes just the
        // bucket made here. If it cannot, the next write restricts it instead.
        try {
          await directory.delete();
        } catch (deleteError, stackTrace) {
          logCacheFailure(
            'Envelope cache bucket cleanup failed',
            error: deleteError,
            stackTrace: stackTrace,
          );
        }
        rethrow;
      }
      if (!await _realDirectoryExists(directory)) {
        throw FileSystemException(
          'Envelope cache account bucket is missing',
          directory.path,
        );
      }
      _preparedBuckets.add(directory.path);
    });
    _directoryCreations = creation.then<void>((_) {}, onError: (_) {});
    _bucketPreparations[directory.path] = creation;
    // Forget the preparation once it settles. Callbacks use block bodies: an
    // expression body would return the failed future it removed, which then
    // surfaces as an unhandled error.
    unawaited(
      creation.then<void>(
        (_) {
          _bucketPreparations.remove(directory.path);
        },
        onError: (Object _, StackTrace _) {
          _bucketPreparations.remove(directory.path);
        },
      ),
    );
    await creation;
  }

  /// Restricts what an earlier build wrote into [root] with default
  /// permissions. Concurrent first reads share one sweep. A failed sweep stays
  /// memoized for this process and can be retried after restart. The sweep
  /// marks buckets it secured, so a bucket is not walked again on its first
  /// write.
  Future<void> _sweepRoot(Directory root) async {
    if (_restrictedRoots.contains(root.path)) return;
    try {
      if (!await _realDirectoryExists(root)) {
        throw FileSystemException(
          'Envelope cache root is missing',
          root.path,
        );
      }
      await restrictCacheTreeOnce(root);
      if (!await _realDirectoryExists(root)) {
        throw FileSystemException(
          'Envelope cache root is missing',
          root.path,
        );
      }
      _restrictedRoots.add(root.path);
    } catch (error, stackTrace) {
      if (_reportedRootSweepFailures.add(root.path)) {
        logCacheFailure(
          'Envelope cache root sweep failed at ${redactDiagnostic(root.path)}',
          error: error,
          stackTrace: stackTrace,
        );
      }
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  File _bucketMarker(Directory bucket) => cacheBucketPreparationMarker(bucket);

  Future<bool> _excludeFromBackup(Directory directory) async {
    if (defaultTargetPlatform != TargetPlatform.iOS) return true;
    try {
      await _iosBackupChannel.invokeMethod<void>(
        'excludeFromBackup',
        directory.path,
      );
      return true;
    } catch (e) {
      debugPrint(
        'Envelope cache backup exclusion failed: ${redactDiagnostic(e)}',
      );
      return false;
    }
  }

  String _bucketForKey(String key) {
    final accountId = _lifecycle.accountIdForKey(key);
    return accountId == null
        ? 'unscoped'
        : 'account-${sha256.convert(utf8.encode(accountId))}';
  }

  Future<void> put(String key, Envelope env) async {
    final lease = _lifecycle.acquireForKey(key);
    try {
      await _serializeKeyOperation(key, () => _putWithLease(key, env, lease));
      lease.ensureOpen();
    } finally {
      lease.release();
    }
  }

  /// Version of the last successful full replacement written for [key].
  int replacementGeneration(String key) => _replacementGenerations[key] ?? 0;

  bool isGenerationCurrent(String key, int generation) =>
      replacementGeneration(key) == generation;

  /// Writes a full server response and advances its key generation only when
  /// the envelope reached disk successfully.
  Future<bool> putReplacement(String key, Envelope env) async {
    final lease = _lifecycle.acquireForKey(key);
    try {
      return await _serializeKeyOperation(key, () async {
        final written = await _putWithLease(key, env, lease);
        lease.ensureOpen();
        if (written) {
          _replacementGenerations[key] = replacementGeneration(key) + 1;
        }
        return written;
      });
    } finally {
      lease.release();
    }
  }

  Future<Envelope?> get(String key) async {
    final lease = _lifecycle.acquireForKey(key);
    try {
      final env = await _getWithLease(key, lease);
      lease.ensureOpen();
      return env;
    } finally {
      lease.release();
    }
  }

  /// Removes the cached copy for [key]. Used when a known-stale entry must
  /// not be served as the last good copy (a mutation landed but its
  /// confirming refresh failed, so the cached value is pre-mutation).
  Future<void> delete(String key) async {
    final lease = _lifecycle.acquireForKey(key);
    try {
      await _serializeKeyOperation(key, () async {
        await _deleteWithLease(key, lease);
      });
      lease.ensureOpen();
    } finally {
      lease.release();
    }
  }

  /// Deletes [key] only when no newer full server response replaced it.
  /// Writes and deletes for a key are serialized so a later replacement write
  /// cannot be removed by this denial's delayed file operations.
  Future<bool> deleteIfUnchanged(String key, int expectedGeneration) async {
    final lease = _lifecycle.acquireForKey(key);
    try {
      return await _serializeKeyOperation(key, () async {
        if (!isGenerationCurrent(key, expectedGeneration)) {
          return false;
        }
        await _deleteWithLease(key, lease);
        _replacementGenerations[key] = expectedGeneration + 1;
        lease.ensureOpen();
        return true;
      });
    } finally {
      lease.release();
    }
  }

  Future<T> _serializeKeyOperation<T>(
    String key,
    Future<T> Function() operation,
  ) {
    final previous = _keyOperationTails[key] ?? Future<void>.value();
    final finished = Completer<void>();
    final tail = finished.future;
    _keyOperationTails[key] = tail;

    Future<T> run() async {
      await previous;
      try {
        return await operation();
      } finally {
        if (identical(_keyOperationTails[key], tail)) {
          _keyOperationTails.remove(key);
        }
        finished.complete();
      }
    }

    return run();
  }

  Future<void> _deleteWithLease(String key, AccountCacheLease lease) async {
    Object? firstFailure;
    StackTrace? firstFailureStack;
    void recordFailure(Object error, StackTrace stackTrace) {
      firstFailure ??= error;
      firstFailureStack ??= stackTrace;
    }

    // Record the removal intent before touching either representation. If
    // one delete and the normal invalidation marker fail together, this
    // independent durable marker keeps both live and cold readers from
    // serving the stale envelope.
    File? intent;
    File? failClosed;
    try {
      intent = await _deletionIntentFile(key);
      await writeCacheFile(intent, '');
      if (!await intent.exists()) {
        throw StateError('Envelope deletion intent was not persisted');
      }
    } catch (e, s) {
      if (e is AccountCacheClosedException) rethrow;
      logCacheFailure(
        'Envelope cache deletion intent write failed',
        error: e,
        stackTrace: s,
      );
      // A malformed or unwritable .pending path cannot be the fail-closed
      // record. Keep a separate durable marker before touching either
      // envelope representation, and verify that marker independently.
      try {
        failClosed = await _failClosedFile(key);
        await writeCacheFile(failClosed, '');
        if (!await failClosed.exists()) {
          throw StateError('Envelope fail-closed marker was not persisted');
        }
      } catch (fallbackError, fallbackStack) {
        if (fallbackError is AccountCacheClosedException) rethrow;
        recordFailure(fallbackError, fallbackStack);
        lease.ensureOpen();
        throw CachePurgeException.withCause(
          CacheName.envelopes,
          firstFailure!,
          firstFailureStack ?? StackTrace.current,
        );
      }
    }
    final files = <File>[];
    try {
      files.add(await _file(key));
    } catch (e, s) {
      if (e is AccountCacheClosedException) rethrow;
      recordFailure(e, s);
    }
    try {
      files.add(await _legacyFile(key));
    } catch (e, s) {
      if (e is AccountCacheClosedException) rethrow;
      recordFailure(e, s);
    }
    for (final file in files) {
      try {
        if (await file.exists()) await file.delete();
      } catch (e, s) {
        if (e is AccountCacheClosedException) rethrow;
        recordFailure(e, s);
      }
      try {
        if (await file.exists()) {
          recordFailure(
            StateError('Envelope cache target remains'),
            StackTrace.current,
          );
        }
      } catch (e, s) {
        recordFailure(e, s);
      }
    }
    try {
      final invalidation = await _invalidationFile(key);
      if (firstFailure != null) {
        await writeCacheFile(invalidation, '');
      } else if (await invalidation.exists()) {
        await invalidation.delete();
      }
    } catch (e, s) {
      if (e is AccountCacheClosedException) rethrow;
      recordFailure(e, s);
    }
    if (firstFailure == null && intent != null) {
      try {
        if (await intent.exists()) await intent.delete();
      } catch (e, s) {
        if (e is AccountCacheClosedException) rethrow;
        recordFailure(e, s);
      }
    }
    if (firstFailure == null && failClosed != null) {
      try {
        if (await failClosed.exists()) await failClosed.delete();
        if (await failClosed.exists()) {
          recordFailure(
            StateError('Envelope fail-closed marker remains'),
            StackTrace.current,
          );
        }
      } catch (e, s) {
        if (e is AccountCacheClosedException) rethrow;
        recordFailure(e, s);
      }
    }
    lease.ensureOpen();
    if (firstFailure != null) {
      throw CachePurgeException.withCause(
        CacheName.envelopes,
        firstFailure!,
        firstFailureStack ?? StackTrace.current,
      );
    }
  }

  /// Removes every envelope owned by [accountId] and verifies the same
  /// account namespace while cold, including entries from the old filename
  /// format. Other account namespaces are not inspected or modified.
  Future<void> purgeAccount(String accountId) async {
    try {
      await _lifecycle.beginRemoval(accountId);
    } catch (e, s) {
      throw CachePurgeException.withCause(CacheName.envelopes, e, s);
    }
    Object? firstFailure;
    StackTrace? firstFailureStack;
    Directory? directory;
    var legacyPurgeSucceeded = false;

    void recordFailure(String message, Object error, StackTrace stackTrace) {
      logCacheFailure(message, error: error, stackTrace: stackTrace);
      firstFailure ??= error;
      firstFailureStack ??= stackTrace;
    }

    if (_override == null) {
      try {
        // Resolve without preparing so shared legacy data can be purged before
        // a failed migration blocks access to the private fallback.
        await resolveCacheSupportLocation();
      } catch (e, s) {
        recordFailure(
          'cache support resolution failed during account removal',
          e,
          s,
        );
      }
      try {
        await purgeLegacyBoardCache(accountId);
        legacyPurgeSucceeded = true;
      } catch (e, s) {
        recordFailure(
          'legacy board cache purge failed during account removal',
          e,
          s,
        );
      }
    }

    try {
      directory = await _directory();
    } catch (e, s) {
      final failedMigrationWasAlreadyPurged =
          legacyPurgeSucceeded && e is CacheSupportMigrationException;
      if (failedMigrationWasAlreadyPurged) {
        logCacheFailure(
          'account board cache migration failed; legacy purge succeeded',
          error: e,
          stackTrace: s,
        );
      } else {
        recordFailure(
          'board cache directory resolution failed during account removal',
          e,
          s,
        );
      }
    }

    if (directory == null && legacyPurgeSucceeded) {
      _forgetPreparedBuckets(
        'account-${sha256.convert(utf8.encode(accountId))}',
      );
    }

    if (directory != null) {
      final namespace = Directory(
        '${directory.path}/account-${sha256.convert(utf8.encode(accountId))}',
      );
      final invalidationNamespace = Directory(
        '${directory.parent.path}/envelope_cache_invalidations/account-${sha256.convert(utf8.encode(accountId))}',
      );
      final deletionIntentNamespace = Directory(
        '${directory.parent.path}/envelope_cache_delete_intents/account-${sha256.convert(utf8.encode(accountId))}',
      );
      final failClosedNamespace = Directory(
        '${directory.parent.path}/envelope_cache_fail_closed/account-${sha256.convert(utf8.encode(accountId))}',
      );
      // The buckets are about to be removed, so the next write of any root must
      // check and restrict them again.
      _forgetPreparedBuckets(
        'account-${sha256.convert(utf8.encode(accountId))}',
      );
      try {
        if (await namespace.exists()) await namespace.delete(recursive: true);
      } catch (e, s) {
        recordFailure(
          'account board bucket deletion failed at '
          '${redactDiagnostic(namespace.path)}',
          e,
          s,
        );
      }
      try {
        if (await failClosedNamespace.exists()) {
          await failClosedNamespace.delete(recursive: true);
        }
      } catch (e, s) {
        recordFailure(
          'account fail-closed marker deletion failed at '
          '${redactDiagnostic(failClosedNamespace.path)}',
          e,
          s,
        );
      }
      try {
        if (await invalidationNamespace.exists()) {
          await invalidationNamespace.delete(recursive: true);
        }
      } catch (e, s) {
        recordFailure(
          'account invalidation marker deletion failed at '
          '${redactDiagnostic(invalidationNamespace.path)}',
          e,
          s,
        );
      }
      try {
        if (await deletionIntentNamespace.exists()) {
          await deletionIntentNamespace.delete(recursive: true);
        }
      } catch (e, s) {
        recordFailure(
          'account deletion intent removal failed at '
          '${redactDiagnostic(deletionIntentNamespace.path)}',
          e,
          s,
        );
      }

      // Remove entries written by the old reversible filename scheme too.
      // This compatibility path is read-only for new writes.
      try {
        final legacyTargets = <FileSystemEntity>[];
        await for (final entry in directory.list(followLinks: false)) {
          final key = _decodedLegacyKey(entry);
          if (key != null && key.startsWith('$accountId-')) {
            legacyTargets.add(entry);
          }
        }
        await Future.wait(
          legacyTargets.map((target) async {
            try {
              await target.delete();
            } catch (e, s) {
              recordFailure(
                'legacy envelope target deletion failed at '
                '${redactDiagnostic(target.path)}',
                e,
                s,
              );
            }
          }),
        );
      } catch (e, s) {
        recordFailure(
          'legacy envelope targets could not be enumerated in '
          '${redactDiagnostic(directory.path)}',
          e,
          s,
        );
      }

      // Cold verification happens after every delete attempt.
      try {
        if (await namespace.exists() && !await _hasEntries(namespace)) {
          await namespace.delete();
        }
        await for (final entry in directory.list(followLinks: false)) {
          final key = _decodedLegacyKey(entry);
          if (key != null && key.startsWith('$accountId-')) {
            recordFailure(
              'legacy envelope target remains at '
              '${redactDiagnostic(entry.path)}',
              StateError('Envelope cache targets remain'),
              StackTrace.current,
            );
          }
        }
        if (await namespace.exists() && await _hasEntries(namespace)) {
          recordFailure(
            'account envelope bucket remains at '
            '${redactDiagnostic(namespace.path)}',
            StateError('Envelope cache targets remain'),
            StackTrace.current,
          );
        }
        if (await invalidationNamespace.exists() &&
            await _hasEntries(invalidationNamespace)) {
          recordFailure(
            'account invalidations remain at '
            '${redactDiagnostic(invalidationNamespace.path)}',
            StateError('Envelope invalidations remain'),
            StackTrace.current,
          );
        }
        if (await deletionIntentNamespace.exists() &&
            await _hasEntries(deletionIntentNamespace)) {
          recordFailure(
            'account deletion intents remain at '
            '${redactDiagnostic(deletionIntentNamespace.path)}',
            StateError('Envelope deletion intents remain'),
            StackTrace.current,
          );
        }
        if (await failClosedNamespace.exists() &&
            await _hasEntries(failClosedNamespace)) {
          recordFailure(
            'account fail-closed markers remain at '
            '${redactDiagnostic(failClosedNamespace.path)}',
            StateError('Envelope fail-closed markers remain'),
            StackTrace.current,
          );
        }
      } catch (e, s) {
        recordFailure('account envelope cache verification failed', e, s);
      }
    }

    if (firstFailure != null) {
      throw CachePurgeException.withCause(
        CacheName.envelopes,
        firstFailure!,
        firstFailureStack ?? StackTrace.current,
      );
    }
  }

  /// Fetches via [fetch], caching the result under [key]; on failure falls
  /// back to the cached copy, rethrowing only when there is none.
  Future<Envelope> fetchOrCached(
    String key,
    Future<Envelope> Function() fetch,
  ) async {
    final lease = _lifecycle.acquireForKey(key);
    try {
      try {
        final env = await fetch();
        lease.ensureOpen();
        await _serializeKeyOperation(key, () => _putWithLease(key, env, lease));
        lease.ensureOpen();
        return env;
      } catch (e, s) {
        if (e is AccountCacheClosedException) rethrow;
        final cached = await _getWithLease(key, lease);
        lease.ensureOpen();
        if (cached != null) return cached;
        Error.throwWithStackTrace(e, s);
      }
    } finally {
      lease.release();
    }
  }

  /// Fetches via [fetch] and caches the result, rethrowing on failure. Unlike
  /// [fetchOrCached] there is no fallback to the cached copy: the caller
  /// already knows the cached state is stale (a mutation landed but its
  /// confirming refresh failed, so serving it would be wrong).
  Future<Envelope> fetchAndCache(
    String key,
    Future<Envelope> Function() fetch,
  ) async {
    final lease = _lifecycle.acquireForKey(key);
    try {
      final env = await fetch();
      lease.ensureOpen();
      await _serializeKeyOperation(key, () => _putWithLease(key, env, lease));
      lease.ensureOpen();
      return env;
    } finally {
      lease.release();
    }
  }

  Future<bool> _putWithLease(
    String key,
    Envelope env,
    AccountCacheLease lease,
  ) async {
    var written = false;
    try {
      final file = await _file(key, requireBackupExclusion: true);
      // Envelope data normally contains board state, not credentials, but the
      // redaction boundary also protects an accidental server echo.
      await writeCacheFile(file, redactDiagnostic(jsonEncode(env.raw)));
      written = true;
      var invalidationCleared = false;
      try {
        final invalidation = await _invalidationFile(key);
        if (await invalidation.exists()) await invalidation.delete();
        invalidationCleared = true;
      } catch (clearError, clearStack) {
        // Leaving an invalidation marker in place is fail-closed: a fresh
        // result may be cached for a later retry, but it will not make a
        // previously invalidated fallback readable. Logged, so a marker that
        // never clears is not mistaken for an ordinary miss.
        logCacheFailure(
          'Envelope cache invalidation marker not cleared',
          error: clearError,
          stackTrace: clearStack,
        );
      }
      if (invalidationCleared) {
        try {
          final intent = await _deletionIntentFile(key);
          if (await intent.exists()) await intent.delete();
        } catch (clearError, clearStack) {
          // A pending delete intent is also fail-closed until it can be
          // removed by a later successful cache write or delete. Logged for the
          // same reason as the invalidation marker.
          logCacheFailure(
            'Envelope cache delete intent not cleared',
            error: clearError,
            stackTrace: clearStack,
          );
        }
      }
    } catch (e, stackTrace) {
      if (e is AccountCacheClosedException) rethrow;
      logCacheFailure(
        'Envelope cache write failed',
        error: e,
        stackTrace: stackTrace,
      );
      // A failed cache write must never break the fetch that produced it.
    }
    lease.ensureOpen();
    return written;
  }

  Future<Envelope?> _getWithLease(String key, AccountCacheLease lease) async {
    try {
      final failClosed = await _failClosedFile(key);
      if (await _markerExists(failClosed)) return null;
      final intent = await _deletionIntentFile(key);
      if (await _markerExists(intent)) return null;
      final invalidation = await _invalidationFile(key);
      if (await _markerExists(invalidation)) return null;
      final file = await _file(key);
      File source = file;
      if (!await source.exists()) {
        source = await _legacyFile(key);
        if (!await source.exists()) return null;
      }
      final Object? decoded;
      try {
        decoded = jsonDecode(redactDiagnostic(await source.readAsString()));
      } on FormatException catch (error) {
        // The message quotes the source around the failure, and the source is
        // the cached board. Only the position is logged.
        logCacheFailure(
          'Envelope cache entry is not valid JSON',
          error: 'offset ${error.offset ?? 'unknown'}',
        );
        lease.ensureOpen();
        return null;
      }
      final env = Envelope.parse((decoded as Map).cast());
      lease.ensureOpen();
      return env;
    } catch (e, stackTrace) {
      if (e is AccountCacheClosedException) rethrow;
      // Still a miss. The stack tells an unwritable cache from a corrupt entry.
      logCacheFailure(
        'Envelope cache read failed',
        error: e,
        stackTrace: stackTrace,
      );
      lease.ensureOpen();
      return null; // Corrupt or unreadable cache entry — treat as a miss.
    }
  }

  /// A marker path is reserved for a marker file. Any other persisted entity
  /// at that path is treated as fail-closed too, because a blocked marker
  /// write must never make stale content readable again.
  Future<bool> _markerExists(File marker) async {
    return await FileSystemEntity.type(marker.path, followLinks: false) !=
        FileSystemEntityType.notFound;
  }

  Future<Directory> _directory() async {
    return _cacheDirectory('envelope_cache');
  }

  Future<File> _legacyFile(String key) async {
    final directory = await _directory();
    final safe = base64Url.encode(utf8.encode(key));
    return File('${directory.path}/$safe.json');
  }

  String? _decodedLegacyKey(FileSystemEntity entry) {
    final name = entry.uri.pathSegments.lastWhere(
      (segment) => segment.isNotEmpty,
      orElse: () => '',
    );
    if (!name.endsWith('.json')) return null;
    try {
      return utf8.decode(
        base64Url.decode(name.substring(0, name.length - '.json'.length)),
      );
    } on FormatException {
      return null;
    }
  }

  Future<bool> _hasEntries(Directory directory) async {
    await for (final _ in directory.list(recursive: true, followLinks: false)) {
      return true;
    }
    return false;
  }
}
