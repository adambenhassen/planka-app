import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'cache_log.dart';
import 'cache_purge.dart';
import 'security_redaction.dart';

final class ParsedCacheIndexEntry {
  const ParsedCacheIndexEntry(this.json, this.cacheObject);

  final Map<String, dynamic> json;
  final CacheObject cacheObject;
}

/// Reads process environment values. Tests replace this to model platform
/// home variables without mutating the host environment.
@visibleForTesting
String? Function(String name) cacheEnvironmentVariable =
    (name) => Platform.environment[name];

/// Parses valid rows from a cache index and logs malformed rows individually.
List<ParsedCacheIndexEntry> parseCacheIndexEntries(List<dynamic> entries) {
  final parsed = <ParsedCacheIndexEntry>[];
  for (var position = 0; position < entries.length; position++) {
    try {
      final element = entries[position];
      if (element is! Map<String, dynamic>) {
        throw const FormatException('Cache index entry is not an object');
      }
      final json = Map<String, dynamic>.from(element);
      final cacheObject = CacheObject.fromMap(json);
      if (cacheObject.id == null) {
        throw const FormatException('Cache index entry has no id');
      }
      parsed.add(ParsedCacheIndexEntry(json, cacheObject));
    } on Object catch (error, stackTrace) {
      logCacheFailure(
        'cache index entry $position could not be parsed',
        error: redactDiagnostic(error),
        stackTrace: stackTrace,
      );
    }
  }
  return parsed;
}

/// Owner-only permissions for the board and image caches.
///
/// Dart's stdlib cannot create files with a mode, so POSIX open and fchmod set
/// 0600 before cache bytes are written. Existing entries and directories use
/// chmod. Cache directories are owner-only, so their creation window is private.
///
/// Only Linux and macOS are restricted. Windows uses a different permission
/// model, and iOS and Android keep their caches in app-private sandboxes.
bool get cachePermissionsApply {
  final os = cachePlatformName();
  return os == 'linux' || os == 'macos';
}

/// The operating system name that decides whether caches are restricted and
/// where the default image cache lives. Tests replace it, because the test
/// host is always Linux or macOS.
String Function() cachePlatformName = () => Platform.operatingSystem;

/// A resolved cache directory and any one-time preparation it requires.
/// Callers can access its path only after [prepare] completes.
class CacheSupportLocation {
  @visibleForTesting
  factory CacheSupportLocation.forTestOverride(Directory directory) =>
      CacheSupportLocation._withoutPreparation(directory);

  CacheSupportLocation._withoutPreparation(Directory directory)
    : _directory = directory,
      _prepare = null;

  CacheSupportLocation._withPreparation(Directory directory, this._prepare)
    : _directory = directory;

  final Directory _directory;
  final Future<void> Function()? _prepare;
  Future<Directory>? _prepared;

  Future<Directory> prepare() async {
    final existing = _prepared;
    if (existing != null) return existing;
    final attempt = _prepareLocation();
    _prepared = attempt;
    try {
      return await attempt;
    } catch (_) {
      if (identical(_prepared, attempt)) _prepared = null;
      rethrow;
    }
  }

  /// Checks whether [path] resolves to this support location without preparing
  /// it or running its migration.
  Future<bool> matchesPath(String path) async =>
      p.equals(await _resolveLinks(path), _directory.path);

  /// The parent is already resolved. Do not follow a link at the entry itself.
  bool overlapsLegacyEntry(String path) {
    final support = _directory.path;
    if (p.equals(path, support) || p.isWithin(path, support)) return true;
    if (!p.isWithin(support, path)) return false;
    // TMPDIR may be a separate directory under support. Only the live
    // board and image trees need protection there.
    final root = p.split(p.relative(path, from: support)).first;
    return _boardCacheRoots.contains(root) ||
        _legacyImageNamespace.hasMatch(root);
  }

  Future<Directory> _prepareLocation() async {
    await _prepare?.call();
    return _directory;
  }
}

/// Resolves the application support location without migrating cache data.
/// On Linux, path_provider honours XDG_DATA_HOME, which can point into shared
/// temporary storage; that location resolves to a private fallback instead.
Future<CacheSupportLocation> resolveCacheSupportLocation({
  bool forMacOSIndexPurge = false,
}) async {
  final support = await _applicationSupportDirectoryWithoutSharedCreation();
  final resolvedSupport = Directory(await _resolveLinks(support.path));
  final supportOriginIsShared =
      isSharedTemporaryPath(support.path) ||
      (cachePlatformName() == 'linux' &&
          await _directoryIsWritableByOthers(p.dirname(support.path)));
  final supportTargetIsShared = await _isSharedOrWritableCacheDirectory(
    resolvedSupport.path,
  );
  final supportIsShared = supportOriginIsShared || supportTargetIsShared;
  // An unregistered XDG root cannot be found by purge after an XDG change.
  // Migrate its existing offline data before admitting writes to the fallback.
  final needsFallback = supportIsShared ||
      (cachePlatformName() == 'linux' &&
          !await _rememberCacheSupportRoot(support, resolvedSupport));
  if (!needsFallback) {
    // A cold macOS purge opens a manager to enumerate and verify one account.
    // Purge checks both roots directly, so it must not migrate other accounts
    // just because a fallback also contains indexes.
    if (forMacOSIndexPurge) {
      return CacheSupportLocation._withoutPreparation(resolvedSupport);
    }
    // Returning to an empty support directory after a restart would hide
    // boards and image indexes saved in the private fallback.
    if (cachePermissionsApply && (homeDirectory()?.isNotEmpty ?? false)) {
      final fallback = await cacheFallbackDirectory(_linuxApplicationId);
      if (await fallback.exists()) {
        final Directory validatedFallback;
        try {
          validatedFallback = await _validatePrivateCacheSupportDirectory(
            fallback,
          );
        } on CachePermissionFailure catch (error, stackTrace) {
          logCacheFailure(
            'cache fallback rejected path=${redactDiagnostic(fallback.path)}',
            error: error,
            stackTrace: stackTrace,
          );
          // Keep the private support location active when the fallback has
          // no board or image cache entries, even if it holds other app data.
          if (!await _hasBoardOrImageCacheEntries(fallback)) {
            return CacheSupportLocation._withoutPreparation(resolvedSupport);
          }
          rethrow;
        }
        if (cachePlatformName() == 'macos' &&
            !await _hasBoardOrImageCacheEntries(validatedFallback)) {
          return CacheSupportLocation._withoutPreparation(resolvedSupport);
        }
        if (await _hasSuccessfulSharedSupportMigration(
          validatedFallback,
          resolvedSupport,
        )) {
          return CacheSupportLocation._withoutPreparation(validatedFallback);
        }
        return CacheSupportLocation._withPreparation(
          validatedFallback,
          () => _migrateSharedSupportOnce(
            resolvedSupport,
            validatedFallback,
            moveIndexSiblings: false,
          ),
        );
      }
    }
    return CacheSupportLocation._withoutPreparation(resolvedSupport);
  }
  if (supportIsShared) {
    _ownershipCheckedCacheSupportDirectories.add(resolvedSupport.path);
  }
  final resolvedFallback = await resolvePrivateCacheSupportDirectory();
  if (forMacOSIndexPurge) {
    return CacheSupportLocation._withoutPreparation(resolvedFallback);
  }
  return CacheSupportLocation._withPreparation(resolvedFallback, () async {
    if (supportIsShared) {
      debugPrint(
        'Cache support location is not private; using '
        '${redactDiagnostic(resolvedFallback.path)}',
      );
    }
    await _migrateSharedSupportOnce(
      resolvedSupport,
      resolvedFallback,
      moveIndexSiblings: true,
      unregisteredSupport: cachePlatformName() == 'linux' &&
              _isKnownApplicationSupportRoot(support.path)
          ? support
          : null,
      sharedSource: supportIsShared,
    );
  });
}

Future<bool> _hasBoardOrImageCacheEntries(Directory directory) async {
  try {
    final path = await _resolveLinks(directory.path);
    if (await FileSystemEntity.type(path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return true;
    }

    for (final name in _boardCacheRoots) {
      final root = Directory(p.join(path, name));
      final type = await FileSystemEntity.type(root.path, followLinks: false);
      if (type == FileSystemEntityType.notFound) continue;
      if (type != FileSystemEntityType.directory) return true;
      await for (final entry in root.list(followLinks: false)) {
        if (p.basename(entry.path) != _cacheTreeSweepMarkerName) return true;
      }
    }

    await for (final entry in Directory(path).list(followLinks: false)) {
      final name = p.basename(entry.path);
      if (_legacyImageNamespace.hasMatch(name) ||
          _legacyImageIndex.hasMatch(name)) {
        return true;
      }
    }
    return false;
  } catch (error, stackTrace) {
    logCacheFailure(
      'cache entries could not be inspected '
      'root=${redactDiagnostic(directory.path)}',
      error: error,
      stackTrace: stackTrace,
    );
    return true;
  }
}

const _linuxApplicationId = 'app.planka.planka_app';
const _sharedSupportMigrationMarker = '.shared-support-migration-complete';
const _cacheSupportRootRegistryName = '.planka-cache-support-roots';
const _pendingMovesName = '.planka-pending-cache-moves';
const _cacheSupportRootMarkerPrefix = 'root-';
final _cacheSupportRootMarkerName = RegExp(
  '^$_cacheSupportRootMarkerPrefix[0-9a-f]{64}\$',
);

/// The data home path used by path_provider_linux. Tests replace this to model
/// XDG_DATA_HOME without changing the process environment.
String? Function() linuxXdgDataHomePath = () {
  final xdgDataHome = cacheEnvironmentVariable('XDG_DATA_HOME');
  if (xdgDataHome != null && xdgDataHome.isNotEmpty) return xdgDataHome;
  final home = homeDirectory();
  return home == null || home.isEmpty ? null : p.join(home, '.local', 'share');
};

Future<Directory> _applicationSupportDirectoryWithoutSharedCreation() async {
  if (cachePlatformName() != 'linux') return getApplicationSupportDirectory();
  final dataHome = linuxXdgDataHomePath();
  if (dataHome == null ||
      (!await isSharedTemporaryLocation(dataHome) &&
          !await _directoryIsWritableByOthers(dataHome))) {
    return getApplicationSupportDirectory();
  }

  // path_provider_linux creates the app-specific directory while resolving
  // this path. When XDG_DATA_HOME is shared, select its existing location
  // without invoking that creation path; migration will move it to the private
  // fallback below.
  final candidates = <String>[
    p.join(dataHome, _linuxApplicationId),
    p.join(dataHome, p.basenameWithoutExtension(Platform.resolvedExecutable)),
  ];
  for (final candidate in candidates) {
    if (await Directory(candidate).exists()) return Directory(candidate);
  }
  return Directory(candidates.first);
}

/// Returns false when a required registration failed. Purge independently
/// validates the registry before trusting any of its records.
Future<bool> _rememberCacheSupportRoot(
  Directory sourceSupport,
  Directory resolvedSupport,
) async {
  try {
    final source = p.normalize(sourceSupport.path);
    final resolved = p.normalize(await _resolveLinks(resolvedSupport.path));
    if (!p.isAbsolute(source) ||
        !p.isAbsolute(resolved) ||
        !_isKnownApplicationSupportRoot(source)) {
      return true;
    }
    final home = homeDirectory();
    if (home == null || home.isEmpty) {
      final dataHome = linuxXdgDataHomePath();
      if (dataHome == null || dataHome.isEmpty) return true;
      throw CachePermissionFailure(
        'A home directory is required to record custom cache support roots',
      );
    }
    final contents = jsonEncode({'source': source, 'resolved': resolved});
    if (_recordedCacheSupportRootPaths.contains(contents)) return true;
    final registry = await _localShareRegistry(
      _cacheSupportRootRegistryName,
      create: true,
    );
    if (registry == null) {
      throw CachePermissionFailure(
        'Cache support root registry is unavailable',
      );
    }
    await _writeSupportRootRecord(registry, contents);
    _recordedCacheSupportRootPaths.add(contents);
    return true;
  } on Object catch (error, stackTrace) {
    logCacheFailure(
      'cache support root could not be recorded '
      'path=${redactDiagnostic(sourceSupport.path)}',
      error: error,
      stackTrace: stackTrace,
    );
    return false;
  }
}

Future<File> _writeSupportRootRecord(Directory registry, String contents) async {
  final marker = File(
    p.join(
      registry.path,
      '$_cacheSupportRootMarkerPrefix${sha256.convert(utf8.encode(contents))}',
    ),
  );
  final markerType = await FileSystemEntity.type(
    marker.path,
    followLinks: false,
  );
  if (markerType != FileSystemEntityType.notFound &&
      markerType != FileSystemEntityType.file) {
    throw CachePermissionFailure(
      'Cache support root marker has an unexpected type at '
      '${redactDiagnostic(marker.path)}',
    );
  }
  if (markerType == FileSystemEntityType.file) {
    final ownership = await _entriesOwnedByCurrentUser([marker.path]);
    if (ownership == null || !ownership.contains(marker.path)) {
      throw CachePermissionFailure(
        'Cache support root marker ownership could not be verified at '
        '${redactDiagnostic(marker.path)}',
      );
    }
    await restrictCacheFile(marker.path);
    if (await marker.readAsString() == contents) {
      return marker;
    }
  }
  await writeCacheFile(marker, contents);
  return marker;
}

Future<String> _readRegistryMarker(FileSystemEntity marker) async {
  if (await FileSystemEntity.type(marker.path, followLinks: false) !=
      FileSystemEntityType.file) {
    throw CachePermissionFailure(
      'Cache support root marker is not a regular file at '
      '${redactDiagnostic(marker.path)}',
    );
  }
  final markerOwnership = await _entriesOwnedByCurrentUser([marker.path]);
  if (markerOwnership == null || !markerOwnership.contains(marker.path)) {
    throw CachePermissionFailure(
      'Cache support root marker ownership could not be verified at '
      '${redactDiagnostic(marker.path)}',
    );
  }
  await restrictCacheFile(marker.path);
  final contents = await File(marker.path).readAsString();
  final expectedHash = sha256.convert(utf8.encode(contents)).toString();
  if (p.basename(marker.path) != '$_cacheSupportRootMarkerPrefix$expectedHash') {
    throw CachePermissionFailure(
      'Cache support root marker contents are invalid at '
      '${redactDiagnostic(marker.path)}',
    );
  }
  return contents;
}

/// Store only failed namespaces, never a request to sweep an old TMPDIR.
/// A sibling registry avoids creating the fallback and changing which cache
/// is active on the next launch.
Future<void> retryLegacyImageDeletes(
  CacheSupportLocation activeSupport,
  Set<String> failedThisLaunch,
) async {
  const name = '.planka-pending-image-deletes';
  final unrecorded = failedThisLaunch.toSet();
  Future<Directory?> cacheRegistry() async {
    final fallback = await resolvePrivateCacheSupportDirectory();
    if (unrecorded.isNotEmpty && !await fallback.parent.exists()) {
      await _createRestrictedDirectory(fallback.parent.path);
    }
    return _validatedRootRegistry(
      fallback.parent,
      name,
      create: unrecorded.isNotEmpty,
    );
  }

  // A shared ~/.cache cannot hold trusted records. Check both locations on
  // every launch, even if ~/.cache has since become private again.
  Future<Directory?> dataRegistry() =>
      _localShareRegistry(name, create: unrecorded.isNotEmpty);

  for (final open in [cacheRegistry, dataRegistry]) {
    try {
      final registry = await open();
      if (registry == null) continue;
      for (final path in unrecorded.toList()) {
        try {
          await _writeSupportRootRecord(registry, path);
          unrecorded.remove(path);
        } catch (error, stackTrace) {
          logCacheFailure(
            'legacy image cache retry could not be recorded',
            error: error,
            stackTrace: stackTrace,
          );
        }
      }
      await _retryRecordedImageDeletes(
        registry,
        activeSupport,
        failedThisLaunch,
      );
    } catch (error, stackTrace) {
      logCacheFailure(
        'legacy image cache retry registry unavailable',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }
}

Future<void> _retryRecordedImageDeletes(
  Directory registry,
  CacheSupportLocation activeSupport,
  Set<String> failedThisLaunch,
) async {
  await for (final marker in registry.list(followLinks: false)) {
    if (!_cacheSupportRootMarkerName.hasMatch(p.basename(marker.path))) continue;
    try {
      final path = await _readRegistryMarker(marker);
      if (failedThisLaunch.contains(path)) continue;
      final parent = p.dirname(path);
      if (!p.isAbsolute(path) ||
          p.normalize(path) != path ||
          !_legacyImageNamespace.hasMatch(p.basename(path)) ||
          await _resolveLinks(parent) != parent) {
        throw CachePermissionFailure('Invalid legacy image cache retry path');
      }
      if (activeSupport.overlapsLegacyEntry(path)) continue;
      await deleteOwnedLegacyCacheEntry(path);
      await marker.delete();
    } catch (error, stackTrace) {
      logCacheFailure(
        'legacy image cache retry incomplete',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }
}

typedef _SupportRootRecord = ({
  File marker,
  String contents,
  String path,
  bool legacy,
  bool sharedSource,
});

Stream<_SupportRootRecord> _cacheSupportRootRecords({
  Directory? pendingRegistry,
}) async* {
  // Upgrades may still have the older raw-path markers under ~/.cache.
  final registries = <({Directory directory, bool legacy})>[];
  if (pendingRegistry != null) {
    registries.add((directory: pendingRegistry, legacy: false));
  } else {
    final registry = await _localShareRegistry(
      _cacheSupportRootRegistryName,
      create: false,
    );
    if (registry != null) registries.add((directory: registry, legacy: false));
    final legacyRegistry = await _legacyCacheSupportRootRegistryForPurge();
    if (legacyRegistry != null) {
      registries.add((directory: legacyRegistry, legacy: true));
    }
  }

  for (final entry in registries) {
    await for (final marker in entry.directory.list(followLinks: false)) {
      final name = p.basename(marker.path);
      if (!_cacheSupportRootMarkerName.hasMatch(name)) continue;
      final contents = await _readRegistryMarker(marker);
      final String source;
      final String path;
      var sharedSource = false;
      if (entry.legacy) {
        source = p.normalize(contents);
        path = source;
      } else {
        final decoded = jsonDecode(contents);
        if (decoded is! Map<String, dynamic> ||
            decoded['source'] is! String ||
            decoded['resolved'] is! String) {
          throw CachePermissionFailure(
            'Cache support root marker contents are invalid at '
            '${redactDiagnostic(marker.path)}',
          );
        }
        source = p.normalize(decoded['source'] as String);
        path = p.normalize(decoded['resolved'] as String);
        sharedSource = pendingRegistry != null && decoded['shared'] == true;
      }
      if (!p.isAbsolute(source) ||
          !p.isAbsolute(path) ||
          !_isKnownApplicationSupportRoot(source)) {
        throw CachePermissionFailure(
          'Cache support root marker paths are invalid at '
          '${redactDiagnostic(marker.path)}',
        );
      }
      yield (
        marker: File(marker.path),
        contents: contents,
        path: path,
        legacy: entry.legacy,
        sharedSource: sharedSource,
      );
    }
  }
}

/// A completed migration no longer needs its shared source for future purges.
/// Keep the record on any uncertainty, including leftover index side files.
Future<void> _retireMigratedSupportRoot(Directory source) async {
  if (cachePlatformName() != 'linux' ||
      !await source.exists() ||
      !await _isSharedOrWritableCacheDirectory(source.path)) {
    return;
  }
  await for (final record in _cacheSupportRootRecords()) {
    if (record.path != source.path) continue;
    if (await _resolveLinks(record.path) != record.path) return;
    final owned = await _entriesOwnedByCurrentUser([record.path]);
    if (owned == null || !owned.contains(record.path)) return;
    await for (final entry in source.list(followLinks: false)) {
      final name = p.basename(entry.path);
      if (_boardCacheRoots.contains(name) || name.startsWith('planka-images-')) {
        return;
      }
    }
    await record.marker.delete();
    _recordedCacheSupportRootPaths.remove(record.contents);
  }
}

Future<List<Directory>> _recordedCacheSupportRootsForPurge({
  Directory? pendingRegistry,
  required List<_SupportRootRecord> pending,
}) async {
  final directories = <Directory>[];
  await for (final record in _cacheSupportRootRecords(
    pendingRegistry: pendingRegistry,
  )) {
    final path = record.path;
    final pathType = await FileSystemEntity.type(path, followLinks: false);
    if (pendingRegistry != null) pending.add(record);
    if (pathType == FileSystemEntityType.notFound) continue;
    if (pathType != FileSystemEntityType.directory) {
      throw CachePermissionFailure(
        'Recorded cache support target is not a directory at '
        '${redactDiagnostic(path)}',
      );
    }
    final resolved = p.normalize(await _resolveLinks(path));
    if (resolved != path) {
      throw CachePermissionFailure(
        'Recorded cache support root resolves to a different path at '
        '${redactDiagnostic(path)}',
      );
    }
    // Only a move recorded as shared from the start can use a shared
    // ancestor. The resolved directory and each purge target must be ours.
    if (!record.sharedSource &&
        (await isSharedTemporaryLocation(path) ||
            await _directoryIsWritableByOthers(path))) {
      throw CachePermissionFailure(
        'Recorded cache support target is no longer private at '
        '${redactDiagnostic(path)}',
      );
    }
    final supportOwnership = await _entriesOwnedByCurrentUser([path]);
    if (supportOwnership == null || !supportOwnership.contains(path)) {
      throw CachePermissionFailure(
        'Recorded cache support target ownership could not be verified at '
        '${redactDiagnostic(path)}',
      );
    }
    _ownershipCheckedCacheSupportDirectories.add(path);
    if (pendingRegistry == null && !record.legacy) {
      _recordedCacheSupportRootPaths.add(record.contents);
    }
    directories.add(Directory(path));
  }
  return directories;
}

Future<Directory?> _legacyCacheSupportRootRegistryForPurge() async {
  final home = homeDirectory();
  if (home == null || home.isEmpty) return null;
  if (!p.isAbsolute(home)) {
    throw CachePermissionFailure('Home directory for cache roots is relative');
  }

  final cacheRootPath = p.join(home, '.cache');
  final registryPath = p.join(cacheRootPath, _cacheSupportRootRegistryName);
  final registryType = await FileSystemEntity.type(
    registryPath,
    followLinks: false,
  );
  if (registryType == FileSystemEntityType.notFound) return null;
  if (registryType != FileSystemEntityType.directory) {
    throw CachePermissionFailure(
      'Legacy cache root registry is not a directory at '
      '${redactDiagnostic(registryPath)}',
    );
  }

  final resolvedCacheRoot = p.normalize(await _resolveLinks(cacheRootPath));
  if (await FileSystemEntity.type(resolvedCacheRoot, followLinks: false) !=
      FileSystemEntityType.directory) {
    throw CachePermissionFailure(
      'Legacy cache root is not a directory at '
      '${redactDiagnostic(cacheRootPath)}',
    );
  }
  final resolvedDataRoot = p.normalize(
    await _resolveLinks(p.join(home, '.local', 'share')),
  );
  if (p.equals(
    p.join(resolvedCacheRoot, _cacheSupportRootRegistryName),
    p.join(resolvedDataRoot, _cacheSupportRootRegistryName),
  )) {
    return null;
  }
  if (await isSharedTemporaryLocation(cacheRootPath) ||
      await isSharedTemporaryLocation(resolvedCacheRoot) ||
      await _directoryIsWritableByOthers(p.dirname(cacheRootPath)) ||
      await _directoryIsWritableByOthers(resolvedCacheRoot)) {
    throw CachePermissionFailure(
      'Legacy cache root is shared or writable by other users at '
      '${redactDiagnostic(cacheRootPath)}',
    );
  }
  final cacheRootOwnership = await _entriesOwnedByCurrentUser([
    resolvedCacheRoot,
  ]);
  if (cacheRootOwnership == null ||
      !cacheRootOwnership.contains(resolvedCacheRoot)) {
    throw CachePermissionFailure(
      'Legacy cache root ownership could not be verified at '
      '${redactDiagnostic(cacheRootPath)}',
    );
  }

  final resolvedRegistryPath = p.normalize(await _resolveLinks(registryPath));
  final expectedRegistryPath = p.join(
    resolvedCacheRoot,
    _cacheSupportRootRegistryName,
  );
  if (resolvedRegistryPath != expectedRegistryPath ||
      await isSharedTemporaryLocation(resolvedRegistryPath) ||
      await _directoryIsWritableByOthers(resolvedRegistryPath)) {
    throw CachePermissionFailure(
      'Legacy cache root registry is not private at '
      '${redactDiagnostic(registryPath)}',
    );
  }
  final registryOwnership = await _entriesOwnedByCurrentUser([
    resolvedRegistryPath,
  ]);
  if (registryOwnership == null ||
      !registryOwnership.contains(resolvedRegistryPath)) {
    throw CachePermissionFailure(
      'Legacy cache root registry ownership could not be verified at '
      '${redactDiagnostic(registryPath)}',
    );
  }
  await restrictCacheDirectory(resolvedRegistryPath);
  return Directory(resolvedRegistryPath);
}

bool _isKnownApplicationSupportRoot(String path) {
  final appNames = <String>{_linuxApplicationId};
  final executableName = p.basenameWithoutExtension(
    Platform.resolvedExecutable,
  );
  if (executableName.isNotEmpty) appNames.add(executableName);
  return appNames.contains(p.basename(path));
}

Future<Directory?> _localShareRegistry(
  String name, {
  required bool create,
}) async {
  final home = homeDirectory();
  if (home == null || home.isEmpty) return null;
  if (!p.isAbsolute(home)) {
    throw CachePermissionFailure('Home directory for cache roots is relative');
  }
  final resolvedHome = await _resolveLinks(home);
  final dataRoot = Directory(
    await _resolveLinks(p.join(resolvedHome, '.local', 'share')),
  );
  return _validatedRootRegistry(dataRoot, name, create: create);
}

Future<Directory?> _validatedRootRegistry(
  Directory dataRoot,
  String name, {
  required bool create,
}) async {
  var dataRootType = await FileSystemEntity.type(
    dataRoot.path,
    followLinks: false,
  );
  if (dataRootType == FileSystemEntityType.notFound) {
    if (!create) return null;
    if (await _isSharedOrWritableCacheDirectory(dataRoot.path)) {
      throw CachePermissionFailure(
        'Cache root storage parent is writable by other users at '
        '${redactDiagnostic(p.dirname(dataRoot.path))}',
      );
    }
    await dataRoot.create(recursive: true);
    dataRootType = await FileSystemEntity.type(
      dataRoot.path,
      followLinks: false,
    );
  }
  if (dataRootType != FileSystemEntityType.directory) {
    throw CachePermissionFailure(
      'Cache root storage is not a directory at '
      '${redactDiagnostic(dataRoot.path)}',
    );
  }
  if (!create &&
      await FileSystemEntity.type(
            p.join(dataRoot.path, name),
            followLinks: false,
          ) ==
          FileSystemEntityType.notFound) {
    // An absent registry contains no trusted data. Do not reject a writable
    // root parent before purge can inspect the private fallback.
    return null;
  }
  if (await _directoryIsWritableByOthers(dataRoot.path)) {
    throw CachePermissionFailure(
      'Cache root storage is writable by other users at '
      '${redactDiagnostic(dataRoot.path)}',
    );
  }
  final dataRootOwnership = await _entriesOwnedByCurrentUser([dataRoot.path]);
  if (dataRootOwnership == null || !dataRootOwnership.contains(dataRoot.path)) {
    throw CachePermissionFailure(
      'Cache root storage ownership could not be verified at '
      '${redactDiagnostic(dataRoot.path)}',
    );
  }

  final registry = Directory(p.join(dataRoot.path, name));
  var registryType = await FileSystemEntity.type(
    registry.path,
    followLinks: false,
  );
  if (registryType == FileSystemEntityType.notFound) {
    if (!create) return null;
    if (await _directoryIsWritableByOthers(dataRoot.path)) {
      throw CachePermissionFailure(
        'Cache root storage is writable by other users at '
        '${redactDiagnostic(dataRoot.path)}',
      );
    }
    await registry.create();
    await restrictCacheDirectory(registry.path);
    registryType = await FileSystemEntity.type(
      registry.path,
      followLinks: false,
    );
  }
  if (registryType == FileSystemEntityType.directory &&
      await _directoryIsWritableByOthers(dataRoot.path)) {
    throw CachePermissionFailure(
      'Cache root storage is writable by other users at '
      '${redactDiagnostic(dataRoot.path)}',
    );
  }
  if (registryType != FileSystemEntityType.directory) {
    throw CachePermissionFailure(
      'Cache root registry is not a directory at '
      '${redactDiagnostic(registry.path)}',
    );
  }
  if (await _directoryIsWritableByOthers(registry.path)) {
    throw CachePermissionFailure(
      'Cache root registry is writable by other users at '
      '${redactDiagnostic(registry.path)}',
    );
  }
  final registryOwnership = await _entriesOwnedByCurrentUser([registry.path]);
  if (registryOwnership == null || !registryOwnership.contains(registry.path)) {
    throw CachePermissionFailure(
      'Cache root registry ownership could not be verified at '
      '${redactDiagnostic(registry.path)}',
    );
  }
  await restrictCacheDirectory(registry.path);
  return registry;
}

/// The prepared application support directory every cache lives under.
Future<Directory> cacheSupportDirectory() async =>
    (await resolveCacheSupportLocation()).prepare();

/// Resolves the platform temporary directory for image caches that do not use
/// the application support directory.
Future<CacheSupportLocation> resolveTemporaryCacheLocation() async =>
    CacheSupportLocation._withoutPreparation(await getTemporaryDirectory());

/// Resolves the support location and completes its one-time cache migration.
Future<Directory> prepareCacheSupportDirectory() async {
  final location = await resolveCacheSupportLocation();
  return location.prepare();
}

/// Secures existing desktop caches during startup, including signed-out
/// launches. Startup calls this without waiting for it. Each cache access
/// secures its own account namespace before using its data while this legacy
/// sweep continues in the background.
Future<void> prepareDesktopCachePermissionsAtLaunch() async {
  if (!cachePermissionsApply) return;
  if (cachePlatformName() == 'linux') {
    Directory? preparedSupport;
    try {
      preparedSupport = await prepareCacheSupportDirectory();
    } catch (error, stackTrace) {
      logCacheFailure(
        'desktop cache permission preparation failed at startup',
        error: error,
        stackTrace: stackTrace,
      );
    }
    if (preparedSupport != null) {
      try {
        await _restrictExistingCacheEntries(preparedSupport);
      } catch (error, stackTrace) {
        logCacheFailure(
          'desktop cache permission sweep failed at startup',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }

    final locations = <String>{};
    if (preparedSupport != null) locations.add(preparedSupport.path);
    try {
      locations.add(
        (await _applicationSupportDirectoryWithoutSharedCreation()).path,
      );
    } catch (error, stackTrace) {
      logCacheFailure(
        'application support cache location could not be resolved at startup',
        error: error,
        stackTrace: stackTrace,
      );
    }
    try {
      locations.add(
        (await cacheFallbackDirectory(_linuxApplicationId)).path,
      );
    } catch (error, stackTrace) {
      logCacheFailure(
        'fallback cache location could not be resolved at startup',
        error: error,
        stackTrace: stackTrace,
      );
    }
    try {
      locations.addAll(
        (await _existingDefaultLinuxApplicationSupportDirectories()).map(
          (directory) => directory.path,
        ),
      );
    } catch (error, stackTrace) {
      logCacheFailure(
        'default application support cache locations could not be resolved '
        'at startup',
        error: error,
        stackTrace: stackTrace,
      );
    }
    final sweptLocations = <String>{};
    for (final path in locations) {
      try {
        if (await FileSystemEntity.type(path, followLinks: false) ==
            FileSystemEntityType.notFound) {
          continue;
        }
        final resolvedPath = await _resolveLinks(path);
        if (!sweptLocations.add(p.normalize(resolvedPath))) continue;
        if (preparedSupport != null &&
            p.equals(
              p.normalize(resolvedPath),
              p.normalize(preparedSupport.path),
            )) {
          continue;
        }
        await _restrictExistingOwnedCacheEntries(Directory(resolvedPath));
      } catch (error, stackTrace) {
        logCacheFailure(
          'existing cache permission sweep failed at startup '
          'root=${redactDiagnostic(path)}',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }
    return;
  }

  try {
    final support = await prepareCacheSupportDirectory();
    await _restrictExistingCacheEntries(support);
  } catch (error, stackTrace) {
    logCacheFailure(
      'desktop cache permission preparation failed at startup',
      error: error,
      stackTrace: stackTrace,
    );
  }
  if (cachePlatformName() == 'macos') {
    try {
      await _restrictExistingCacheEntries(
        await getTemporaryDirectory(),
        includeBoardCaches: false,
      );
    } catch (error, stackTrace) {
      logCacheFailure(
        'temporary image cache permission preparation failed at startup',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }
}

Future<void> _restrictExistingOwnedCacheEntries(Directory support) async {
  if (!cachePermissionsApply ||
      await FileSystemEntity.type(support.path, followLinks: false) !=
          FileSystemEntityType.directory) {
    return;
  }
  final supportOwnership = await _entriesOwnedByCurrentUser([support.path]);
  if (supportOwnership == null || !supportOwnership.contains(support.path)) {
    logCacheFailure(
      'existing cache permission sweep skipped; ownership was not verified '
      'root=${redactDiagnostic(support.path)}',
    );
    return;
  }

  for (final name in _boardCacheRoots) {
    try {
      await _restrictExistingOwnedCacheTree(
        Directory(p.join(support.path, name)),
      );
    } catch (error, stackTrace) {
      logCacheFailure(
        'existing cache tree permission sweep failed '
        'root=${redactDiagnostic(p.join(support.path, name))}',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  await for (final entry in support.list(followLinks: false)) {
    final name = p.basename(entry.path);
    if (entry is Directory && _legacyImageNamespace.hasMatch(name)) {
      try {
        await _restrictExistingOwnedCacheTree(entry);
      } catch (error, stackTrace) {
        logCacheFailure(
          'existing image cache permission sweep failed '
          'root=${redactDiagnostic(entry.path)}',
          error: error,
          stackTrace: stackTrace,
        );
      }
    } else if (entry is File && _legacyImageSidecar.hasMatch(name)) {
      final ownership = await _entriesOwnedByCurrentUser([entry.path]);
      if (ownership == null || !ownership.contains(entry.path)) {
        logCacheFailure(
          'existing cache index permission sweep skipped; ownership was '
          'not verified path=${redactDiagnostic(entry.path)}',
        );
        continue;
      }
      try {
        await restrictCacheFile(entry.path);
      } catch (error, stackTrace) {
        logCacheFailure(
          'existing cache index permission sweep failed '
          'path=${redactDiagnostic(entry.path)}',
          error: error,
          stackTrace: stackTrace,
        );
      }
    } else if (entry is File &&
        _legacyImageIndex.hasMatch(name) &&
        !_legacyImageSidecar.hasMatch(name)) {
      for (final suffix in const ['', '-journal', '-wal', '-shm']) {
        final index = '${entry.path}$suffix';
        final type = await FileSystemEntity.type(index, followLinks: false);
        if (type != FileSystemEntityType.file) continue;
        final ownership = await _entriesOwnedByCurrentUser([index]);
        if (ownership == null || !ownership.contains(index)) {
          logCacheFailure(
            'existing cache index permission sweep skipped; ownership was '
            'not verified path=${redactDiagnostic(index)}',
          );
          continue;
        }
        try {
          await restrictCacheFile(index);
        } catch (error, stackTrace) {
          logCacheFailure(
            'existing cache index permission sweep failed '
            'path=${redactDiagnostic(index)}',
            error: error,
            stackTrace: stackTrace,
          );
        }
      }
    }
  }
}

Future<void> _restrictExistingOwnedCacheTree(Directory root) async {
  if (!cachePermissionsApply ||
      await FileSystemEntity.type(root.path, followLinks: false) !=
          FileSystemEntityType.directory) {
    return;
  }
  final rootOwnership = await _entriesOwnedByCurrentUser([root.path]);
  if (rootOwnership == null) {
    throw FileSystemException(
      'Cache ownership could not be verified',
      root.path,
    );
  }
  if (!rootOwnership.contains(root.path)) {
    logCacheFailure(
      'existing cache tree permission sweep skipped; directory is not owned '
      'by the current user root=${redactDiagnostic(root.path)}',
    );
    return;
  }

  await restrictCacheDirectory(root.path);
  final pending = <Directory>[root];
  while (pending.isNotEmpty) {
    final current = pending.removeLast();
    final children = await current.list(followLinks: false).toList();
    final eligible = children
        .where((entry) => entry is Directory || entry is File)
        .toList();
    final ownership = await _entriesOwnedByCurrentUser(
      eligible.map((entry) => entry.path).toList(),
    );
    if (ownership == null) {
      throw FileSystemException(
        'Cache entry ownership could not be verified',
        current.path,
      );
    }
    for (final child in eligible) {
      if (!ownership.contains(child.path)) {
        logCacheFailure(
          'existing cache permission sweep skipped; entry is not owned by '
          'the current user path=${redactDiagnostic(child.path)}',
        );
        continue;
      }
      if (child is Directory) {
        await restrictCacheDirectory(child.path);
        pending.add(child);
      } else if (child is File) {
        await restrictCacheFile(child.path);
      }
    }
  }
}

Future<void> _restrictExistingCacheEntries(
  Directory support, {
  bool includeBoardCaches = true,
}) async {
  if (!cachePermissionsApply ||
      await FileSystemEntity.type(support.path, followLinks: false) !=
          FileSystemEntityType.directory) {
    return;
  }
  if (includeBoardCaches) {
    for (final name in _boardCacheRoots) {
      await _restrictExistingCacheTree(Directory(p.join(support.path, name)));
    }
  }
  await for (final entry in support.list(followLinks: false)) {
    final name = p.basename(entry.path);
    if (entry is Directory && _legacyImageNamespace.hasMatch(name)) {
      await _restrictExistingCacheTree(entry);
    } else if (entry is File && _legacyImageSidecar.hasMatch(name)) {
      try {
        await restrictCacheFile(entry.path);
      } catch (error, stackTrace) {
        logCacheFailure(
          'existing cache index permission sweep failed '
          'path=${redactDiagnostic(entry.path)}',
          error: error,
          stackTrace: stackTrace,
        );
      }
    } else if (entry is File &&
        _legacyImageIndex.hasMatch(name) &&
        !_legacyImageSidecar.hasMatch(name)) {
      try {
        await restrictCacheIndex(entry.path);
      } catch (error, stackTrace) {
        logCacheFailure(
          'existing cache index permission sweep failed '
          'path=${redactDiagnostic(entry.path)}',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }
  }
}

Future<void> _restrictExistingCacheTree(Directory root) async {
  try {
    await restrictCacheTreeOnce(root);
  } catch (error, stackTrace) {
    logCacheFailure(
      'existing cache tree permission sweep failed '
      'root=${redactDiagnostic(root.path)}',
      error: error,
      stackTrace: stackTrace,
    );
  }
}

/// Restricts an existing cache tree once across startup and first access.
/// The durable marker lets later launches skip the legacy walk, while this
/// process-local future makes concurrent callers share the same walk.
Future<void> restrictCacheTreeOnce(Directory root) async {
  if (!cachePermissionsApply) return;
  final path = p.normalize(root.path);
  if (await FileSystemEntity.type(path, followLinks: false) !=
      FileSystemEntityType.directory) {
    return;
  }
  await restrictCacheDirectory(path);
  if (_completedCacheTreeSweeps.contains(path)) {
    if (p.basename(path) == _envelopeBoardRoot) {
      await _markExistingBoardBuckets(Directory(path));
    }
    return;
  }
  final existing = _cacheTreeSweepOperations[path];
  if (existing != null) {
    await existing;
    return;
  }

  late final Future<void> sweep;
  sweep = _prepareCacheTreeSweep(Directory(path)).then<void>(
    (_) {
      _completedCacheTreeSweeps.add(path);
      _cacheTreeSweepOperations.remove(path);
    },
    onError: (Object error, StackTrace stackTrace) {
      Error.throwWithStackTrace(error, stackTrace);
    },
  );
  _cacheTreeSweepOperations[path] = sweep;
  await sweep;
}

Future<void> _prepareCacheTreeSweep(Directory root) async {
  final state = await _cacheTreeSweepState(root);
  final marker = File(p.join(root.path, _cacheTreeSweepMarkerName));
  if (!state.completed) {
    await restrictCacheTree(root.path);
  }
  if (!state.hasCurrentMarker) {
    // Future app writes use owner-only files, so only a completed legacy walk
    // can make this marker safe to trust on later launches.
    await writeCacheFile(marker, _cacheTreeSweepMarkerContents);
  }
  if (p.basename(root.path) == _envelopeBoardRoot) {
    await _markExistingBoardBuckets(
      root,
      treeAlreadyRestricted: !state.completed,
    );
  }
}

Future<void> _markExistingBoardBuckets(
  Directory root, {
  bool treeAlreadyRestricted = false,
}) async {
  await for (final entry in root.list(followLinks: false)) {
    if (entry is! Directory || !p.basename(entry.path).startsWith('account-')) {
      continue;
    }
    final marker = cacheBucketPreparationMarker(entry);
    if (await FileSystemEntity.type(marker.path, followLinks: false) ==
        FileSystemEntityType.file) {
      await restrictCacheFile(marker.path);
    } else {
      if (!treeAlreadyRestricted) await restrictCacheTree(entry.path);
      await writeCacheFile(marker, '');
    }
  }
}

Future<({bool completed, bool hasCurrentMarker})> _cacheTreeSweepState(
  Directory root,
) async {
  final currentMarker = File(p.join(root.path, _cacheTreeSweepMarkerName));
  if (await FileSystemEntity.type(currentMarker.path, followLinks: false) ==
      FileSystemEntityType.file) {
    try {
      await restrictCacheFile(currentMarker.path);
      if (await currentMarker.readAsString() == _cacheTreeSweepMarkerContents) {
        return (completed: true, hasCurrentMarker: true);
      }
    } catch (error, stackTrace) {
      logCacheFailure(
        'cache permission sweep marker read failed '
        'path=${redactDiagnostic(currentMarker.path)}',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  final legacyMarker = File(p.join(root.path, _legacyOwnerOnlyTreeMarkerName));
  if (await FileSystemEntity.type(legacyMarker.path, followLinks: false) ==
      FileSystemEntityType.file) {
    try {
      await restrictCacheFile(legacyMarker.path);
      if (await legacyMarker.readAsString() == '') {
        return (completed: true, hasCurrentMarker: false);
      }
    } catch (error, stackTrace) {
      logCacheFailure(
        'cache permission sweep marker read failed '
        'path=${redactDiagnostic(legacyMarker.path)}',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }
  return (completed: false, hasCurrentMarker: false);
}

/// Removes process-local completion state after a namespace is purged.
void forgetCacheTreePreparation(String path) {
  final normalized = p.normalize(path);
  _completedCacheTreeSweeps.remove(normalized);
  _cacheTreeSweepOperations.remove(normalized);
}

/// Returns the path of the preparation marker beside [bucket].
///
/// The cache writes the marker after restricting a new bucket. For existing
/// board buckets, the startup sweep restricts each unmarked bucket's tree
/// before writing the marker. Requests restrict the bucket directory and
/// the files they access without waiting for the sweep.
File cacheBucketPreparationMarker(Directory bucket) => File(
  p.join(
    bucket.parent.path,
    '$_bucketPreparationMarkerPrefix${p.basename(bucket.path)}',
  ),
);

/// Resolves locations account removal must inspect without preparing them.
/// Fallbacks are only validated when they exist, since purge has nothing to
/// access there otherwise.
Future<List<Directory>> cacheSupportDirectoriesForPurge() async =>
    (await cacheSupportPurgeLocations()).directories;

/// Linux media purge runs after board purge in the mutation queue. Only
/// retire pending moves once all accounts' data has left the source.
Future<({List<Directory> directories, Future<void> Function() retireEmptyMoves})>
cacheSupportPurgeLocations() async {
  final pending = <_SupportRootRecord>[];
  final support = await _applicationSupportDirectoryWithoutSharedCreation();
  final resolvedSupport = Directory(await _resolveLinks(support.path));
  final supportIsShared =
      isSharedTemporaryPath(support.path) ||
      (cachePlatformName() == 'linux' &&
          await _directoryIsWritableByOthers(p.dirname(support.path))) ||
      await _isSharedOrWritableCacheDirectory(resolvedSupport.path);
  if (supportIsShared) {
    _ownershipCheckedCacheSupportDirectories.add(resolvedSupport.path);
  }

  final directories = <Directory>[resolvedSupport];
  final defaultSupportDirectories =
      await _existingDefaultLinuxApplicationSupportDirectories();
  for (final directory in defaultSupportDirectories) {
    _ownershipCheckedCacheSupportDirectories.add(directory.path);
    directories.add(directory);
  }
  if (cachePlatformName() == 'linux') {
    directories.addAll(
      await _recordedCacheSupportRootsForPurge(pending: pending),
    );
  }
  final fallbacks = <String>{
    ..._privateCacheSupportDirectories,
    if ((cachePlatformName() == 'linux' || cachePlatformName() == 'macos') &&
        (homeDirectory()?.isNotEmpty ?? false))
      (await cacheFallbackDirectory(_linuxApplicationId)).path,
  };
  final seenFallbacks = <String>{};
  for (final fallback in fallbacks) {
    if (await FileSystemEntity.type(fallback, followLinks: false) ==
        FileSystemEntityType.notFound) {
      continue;
    }
    final resolvedFallback = Directory(await _resolveLinks(fallback));
    if (!seenFallbacks.add(resolvedFallback.path)) continue;
    if (cachePlatformName() == 'linux' &&
        await FileSystemEntity.type(
          p.join(resolvedFallback.path, _pendingMovesName),
          followLinks: false,
        ) != FileSystemEntityType.notFound) {
      final registry = await _validatedRootRegistry(
        await _validatePrivateCacheSupportDirectory(resolvedFallback),
        _pendingMovesName,
        create: false,
      );
      if (registry != null) {
        directories.addAll(
          await _recordedCacheSupportRootsForPurge(
            pendingRegistry: registry,
            pending: pending,
          ),
        );
      }
    }
    if (await _isSharedOrWritableCacheDirectory(resolvedFallback.path)) {
      // Purge is read-only with respect to location preparation. Inspect an
      // existing unsafe fallback as shared storage and let the ownership checks
      // decide which account entries may be removed.
      _ownershipCheckedCacheSupportDirectories.add(resolvedFallback.path);
    } else {
      _privateCacheSupportDirectories.add(resolvedFallback.path);
    }
    directories.add(resolvedFallback);
  }

  final seen = <String>{};
  return (
    directories: directories
        .where((directory) => seen.add(p.normalize(directory.path)))
        .toList(),
    retireEmptyMoves: () async {
      for (final record in pending) {
        final source = Directory(record.path);
        if (await FileSystemEntity.type(source.path, followLinks: false) ==
                FileSystemEntityType.notFound ||
            !await _hasBoardOrImageCacheEntries(source)) {
          await record.marker.delete();
        }
      }
    },
  );
}

/// Existing XDG default paths may hold cache data from before XDG_DATA_HOME
/// changed. Purge includes them without asking path_provider to create them.
Future<List<Directory>> _existingDefaultLinuxApplicationSupportDirectories() async {
  if (cachePlatformName() != 'linux') return const [];
  final home = homeDirectory();
  if (home == null || home.isEmpty) return const [];

  final appNames = <String>{_linuxApplicationId};
  final executableName =
      p.basenameWithoutExtension(Platform.resolvedExecutable);
  if (executableName.isNotEmpty) appNames.add(executableName);
  final directories = <Directory>[];
  for (final appName in appNames) {
    final path = p.join(home, '.local', 'share', appName);
    if (await FileSystemEntity.type(path, followLinks: false) ==
        FileSystemEntityType.notFound) {
      continue;
    }
    final resolved = await _resolveLinks(path);
    if (await FileSystemEntity.type(resolved, followLinks: false) ==
        FileSystemEntityType.directory) {
      directories.add(Directory(resolved));
    }
  }
  return directories;
}

/// Resolves the private fallback for [appName]. Replaced in tests so they do
/// not write into the real home directory.
Future<Directory> Function(String appName) cacheFallbackDirectory =
    _userCacheDirectory;

/// Resolves and validates the private fallback for [appName]. Purge paths
/// check existence before calling this, so an absent fallback needs no checks.
Future<Directory> resolvePrivateCacheSupportDirectory({
  String appName = _linuxApplicationId,
}) async {
  final fallback = await cacheFallbackDirectory(appName);
  return _validatePrivateCacheSupportDirectory(fallback);
}

/// The home directory the fallback is built from. Replaced in tests, which
/// cannot change the process environment.
String? Function() homeDirectory = () {
  final home = cacheEnvironmentVariable('HOME');
  if (home != null && home.isNotEmpty) return home;
  return cacheEnvironmentVariable('USERPROFILE');
};

/// Keeps Linux's fallback outside the default XDG data home, which may be
/// group-writable and unsafe to use for owner-only caches.
Future<Directory> _userCacheDirectory(String appName) async {
  final home = homeDirectory();
  if (home == null || home.isEmpty) {
    throw CachePermissionFailure('No home directory for the cache fallback');
  }
  final directory = Directory(
    cachePlatformName() == 'linux'
        ? p.join(home, '.cache', appName)
        : p.join(home, '.local', 'share', appName),
  );
  return directory;
}

Future<Directory> _validatePrivateCacheSupportDirectory(
  Directory directory,
) async {
  final resolved = Directory(await _resolveLinks(directory.path));
  if (await isSharedTemporaryLocation(resolved.path)) {
    throw CachePermissionFailure(
      'Cache fallback ${redactDiagnostic(resolved.path)} is in a shared '
      'temporary directory. Move the fallback to a private directory.',
    );
  }
  if (cachePlatformName() == 'linux' &&
      await _directoryIsWritableByOthers(p.dirname(resolved.path))) {
    throw CachePermissionFailure(
      'Cache fallback parent ${redactDiagnostic(p.dirname(resolved.path))} '
      'is writable by other users. Restrict write access to the owner.',
    );
  }
  _privateCacheSupportDirectories.add(resolved.path);
  return resolved;
}

List<String> Function() cacheSharedTemporaryRoots = () => const [
  '/tmp',
  '/var/tmp',
];

List<String> get _sharedTemporaryRoots => cacheSharedTemporaryRoots();

final _ownershipCheckedCacheSupportDirectories = <String>{};
final _privateCacheSupportDirectories = <String>{};
final _recordedCacheSupportRootPaths = <String>{};
final _privatePrimaryGroupChecks = <String, Future<String?>>{};
final _cacheTreeSweepOperations = <String, Future<void>>{};
final _completedCacheTreeSweeps = <String>{};

@visibleForTesting
void resetCachePermissionProcessStateForTesting() {
  _ownershipCheckedCacheSupportDirectories.clear();
  _privateCacheSupportDirectories.clear();
  _recordedCacheSupportRootPaths.clear();
  _privatePrimaryGroupChecks.clear();
  _sharedSupportMigrations.clear();
  _cacheSupportMutationTail = Future<void>.value();
  _cacheTreeSweepOperations.clear();
  _completedCacheTreeSweeps.clear();
}

/// Whether [path] is the shared temporary directory or lies inside it. Other
/// local users can write there, so no cache may live under it.
bool isSharedTemporaryPath(String path) => _sharedTemporaryRoots.any(
  (shared) => p.equals(shared, path) || p.isWithin(shared, path),
);

/// Whether [path], once every symbolic link in it is resolved, lies in shared
/// temporary storage. A link in an ancestor can redirect a path that looks
/// private, so the resolved location is what counts. The roots are resolved
/// too, because /tmp is itself a link on macOS.
Future<bool> isSharedTemporaryLocation(String path) async {
  if (isSharedTemporaryPath(path)) return true;
  final resolved = await _resolveLinks(path);
  if (isSharedTemporaryPath(resolved)) return true;
  for (final root in _sharedTemporaryRoots) {
    final realRoot = await _resolveLinks(root);
    if (p.equals(realRoot, resolved) || p.isWithin(realRoot, resolved)) {
      return true;
    }
  }
  return false;
}

Future<bool> _isSharedOrWritableCacheDirectory(String path) async =>
    await isSharedTemporaryLocation(path) ||
    (cachePlatformName() == 'linux' &&
        await _directoryIsWritableByOthers(p.dirname(path)));

/// Checks each existing ancestor, so a not-yet-created cache path inherits its
/// nearest directory's permissions.
Future<bool> _directoryIsWritableByOthers(String path) async {
  var existing = p.normalize(path);
  while (await FileSystemEntity.type(existing, followLinks: false) ==
      FileSystemEntityType.notFound) {
    final parent = p.dirname(existing);
    if (parent == existing) break;
    existing = parent;
  }
  existing = await _resolveLinks(existing);
  String? primaryGroup;
  while (true) {
    final stat = await FileStat.stat(existing);
    if (stat.type != FileSystemEntityType.directory) {
      _logCacheDirectoryPrivacyRejection(existing, 'ancestor is not a directory');
      return true;
    }
    if ((stat.mode & 0x2) != 0) {
      _logCacheDirectoryPrivacyRejection(existing, 'ancestor is world-writable');
      return true;
    }
    if ((stat.mode & 0x10) != 0) {
      primaryGroup ??= await _primaryGroupName();
      final reason = await _directoryGroupRejection(existing, primaryGroup);
      if (reason != null) {
        _logCacheDirectoryPrivacyRejection(existing, reason);
        return true;
      }
    }
    final parent = p.dirname(existing);
    if (parent == existing) return false;
    existing = parent;
  }
}

Future<String?> _directoryGroupRejection(
  String path,
  String? primaryGroup,
) async {
  if (primaryGroup == null) return 'primary group could not be resolved';
  final directoryGroup = await _directoryGroupName(path);
  if (directoryGroup == null) return 'ancestor group could not be resolved';
  if (directoryGroup != primaryGroup) {
    return 'ancestor group does not match the primary group';
  }
  return _primaryGroupRejection(primaryGroup);
}

void _logCacheDirectoryPrivacyRejection(String path, String reason) {
  logCacheFailure(
    'cache directory privacy check rejected '
    'path=${redactDiagnostic(path)} reason=$reason',
  );
}

/// A matching primary group is safe only when NSS reports no other accounts
/// with it as their primary group or as a supplementary group.
Future<String?> _primaryGroupRejection(String groupName) =>
    _privatePrimaryGroupChecks.putIfAbsent(
      groupName,
      () => _verifyPrivatePrimaryGroup(groupName),
    );

Future<String?> _verifyPrivatePrimaryGroup(String groupName) async {
  if (!await _groupMembershipSourcesAreComplete()) {
    return 'NSS group membership cannot be fully enumerated';
  }

  final userIdResult = await _runPrimaryGroupQuery('id', ['-u']);
  if (userIdResult == null) return 'current user ID lookup failed';
  final userId = int.tryParse((userIdResult.stdout as String).trim());
  if (userId == null || userId < 0) return 'current user ID is invalid';

  final groupsResult = await _runPrimaryGroupQuery('getent', ['group']);
  if (groupsResult == null) return 'group enumeration failed';
  final groups = <List<String>>[];
  final primaryGroupIds = <int>{};
  final groupLines = const LineSplitter().convert(
    groupsResult.stdout as String,
  );
  for (final line in groupLines) {
    if (line.isEmpty) continue;
    final fields = line.split(':');
    if (fields.length < 4 || fields[0].isEmpty) return 'malformed group record';
    final groupId = int.tryParse(fields[2]);
    if (groupId == null || groupId < 0) return 'invalid group ID';
    groups.add(fields);
    if (fields[0] == groupName) primaryGroupIds.add(groupId);
  }
  if (primaryGroupIds.isEmpty) return 'primary group is missing';
  if (primaryGroupIds.length > 1) return 'primary group has conflicting IDs';
  final primaryGroupId = primaryGroupIds.single;

  final usersResult = await _runPrimaryGroupQuery('getent', ['passwd']);
  if (usersResult == null) return 'account enumeration failed';
  final currentUserNames = <String>{};
  var currentUserHasPrimaryGroup = false;
  final userLines = const LineSplitter().convert(usersResult.stdout as String);
  for (final line in userLines) {
    if (line.isEmpty) continue;
    final fields = line.split(':');
    if (fields.length < 4 || fields[0].isEmpty) {
      return 'malformed account record';
    }
    final accountId = int.tryParse(fields[2]);
    final accountGroupId = int.tryParse(fields[3]);
    if (accountId == null ||
        accountId < 0 ||
        accountGroupId == null ||
        accountGroupId < 0) {
      return 'invalid user or group ID in account record';
    }
    if (accountId == userId) {
      currentUserNames.add(fields[0]);
      if (accountGroupId == primaryGroupId) {
        currentUserHasPrimaryGroup = true;
      }
    } else if (accountGroupId == primaryGroupId) {
      return 'another account uses the same primary group';
    }
  }
  if (currentUserNames.isEmpty) return 'current account is missing';
  if (!currentUserHasPrimaryGroup) {
    return 'current account primary group mismatch';
  }

  for (final fields in groups) {
    if (int.parse(fields[2]) != primaryGroupId) continue;
    final members = fields[3].split(',').where((member) => member.isNotEmpty);
    if (members.any((member) => !currentUserNames.contains(member))) {
      return 'another account is a supplementary group member';
    }
  }
  return null;
}

/// NSS enumeration is complete only when account and group membership come
/// exclusively from the local files database. Other providers may omit users
/// from enumeration while still resolving them by name or ID.
Future<bool> _groupMembershipSourcesAreComplete() async {
  late final String configuration;
  try {
    configuration = await cacheNsswitchConfiguration();
  } catch (error, stackTrace) {
    logCacheFailure(
      'cache group membership source could not be verified',
      error: error,
      stackTrace: stackTrace,
    );
    return false;
  }

  return _nssDatabaseUsesOnlyFiles(configuration, 'passwd') &&
      _nssDatabaseUsesOnlyFiles(configuration, 'group') &&
      _nssDatabaseUsesOnlyFiles(
        configuration,
        'initgroups',
        mustExist: false,
      );
}

bool _nssDatabaseUsesOnlyFiles(
  String configuration,
  String database, {
  bool mustExist = true,
}) {
  var found = false;
  for (final rawLine in const LineSplitter().convert(configuration)) {
    final line = rawLine.split('#').first.trim();
    if (line.isEmpty) continue;
    final separator = line.indexOf(':');
    if (separator < 0 || line.substring(0, separator).trim() != database) {
      continue;
    }
    if (found) return false;
    found = true;
    final sources = line
        .substring(separator + 1)
        .trim()
        .split(RegExp(r'\s+'));
    if (sources.length != 1 || sources.single != 'files') return false;
  }
  return found || !mustExist;
}

Future<ProcessResult?> _runPrimaryGroupQuery(
  String executable,
  List<String> arguments,
) async {
  try {
    final result = await cachePrimaryGroupProcess(executable, arguments);
    if (result.exitCode == 0) return result;
    logCacheFailure(
      'cache group privacy could not be verified',
      error: ProcessException(
        executable,
        arguments,
        result.stderr.toString(),
        result.exitCode,
      ),
      stackTrace: StackTrace.current,
    );
  } catch (error, stackTrace) {
    logCacheFailure(
      'cache group privacy could not be verified',
      error: error,
      stackTrace: stackTrace,
    );
  }
  return null;
}

Future<String?> _primaryGroupName() async {
  try {
    final result = await cachePrimaryGroupProcess('id', ['-gn']);
    if (result.exitCode != 0) {
      logCacheFailure(
        'cache primary group could not be determined',
        error: ProcessException(
          'id',
          ['-gn'],
          result.stderr.toString(),
        ),
        stackTrace: StackTrace.current,
      );
      return null;
    }
    final group = (result.stdout as String).trim();
    return group.isEmpty ? null : group;
  } catch (error, stackTrace) {
    logCacheFailure(
      'cache primary group could not be determined',
      error: error,
      stackTrace: stackTrace,
    );
    return null;
  }
}

Future<String?> _directoryGroupName(String path) async {
  try {
    final arguments = ['-c', '%G', '--', path];
    final result = await cachePrimaryGroupProcess('stat', arguments);
    if (result.exitCode != 0) {
      logCacheFailure(
        'cache directory group could not be determined',
        error: ProcessException(
          'stat',
          arguments,
          result.stderr.toString(),
        ),
        stackTrace: StackTrace.current,
      );
      return null;
    }
    final group = (result.stdout as String).trim();
    return group.isEmpty ? null : group;
  } catch (error, stackTrace) {
    logCacheFailure(
      'cache directory group could not be determined',
      error: error,
      stackTrace: stackTrace,
    );
    return null;
  }
}

/// [path] with its symbolic links resolved. A part that does not exist yet is
/// appended to the resolved nearest existing ancestor, so a link above it still
/// counts. A link that cannot be resolved, such as a dangling one, is refused:
/// creating through it would write to an unknown location.
Future<String> _resolveLinks(String path) async {
  var existing = p.normalize(path);
  final missing = <String>[];
  while (await FileSystemEntity.type(existing, followLinks: false) ==
      FileSystemEntityType.notFound) {
    final parent = p.dirname(existing);
    if (parent == existing) break;
    missing.insert(0, p.basename(existing));
    existing = parent;
  }
  if (await FileSystemEntity.type(existing, followLinks: false) !=
      FileSystemEntityType.notFound) {
    try {
      existing = await File(existing).resolveSymbolicLinks();
    } catch (error, stackTrace) {
      final cause = RedactedCacheCause(error, stackTrace);
      logCacheFailure(
        'cache location resolution failed',
        error: cause,
        stackTrace: cause.stackTrace,
      );
      throw CachePermissionFailure(
        'Cache location ${redactDiagnostic(path)} cannot be resolved',
        cause: cause,
      );
    }
  }
  return p.joinAll([existing, ...missing]);
}

/// Resolves symbolic links in a cache path without creating missing parts.
Future<String> resolveCacheLocationPath(String path) => _resolveLinks(path);

/// Coalesces migrations for the same support and fallback paths.
final _sharedSupportMigrations = <String, Future<void>>{};
Future<void> _cacheSupportMutationTail = Future<void>.value();

/// Orders migration, index snapshots and removal. Resolve support locations
/// before entering this queue, since preparing a location may itself migrate.
Future<T> serializeCacheSupportMutation<T>(
  String operationName,
  Future<T> Function() action,
) {
  final operation = _cacheSupportMutationTail.then<T>((_) {
    cacheSupportMutationStartObserver(operationName);
    return action();
  });
  _cacheSupportMutationTail = operation.then<void>(
    (_) {},
    onError: (Object _, StackTrace _) {},
  );
  return operation;
}

@visibleForTesting
void Function(String operation) cacheSupportMutationStartObserver = (_) {};

@visibleForTesting
Future<List<int>> Function(File file) cacheSharedSupportMigrationReadBytes =
    (file) => file.readAsBytes();

final class _SharedSupportMigrationResult {
  const _SharedSupportMigrationResult({
    required this.boardsComplete,
    required this.imagesComplete,
  });

  final bool boardsComplete;
  final bool imagesComplete;
}

Future<void> _migrateSharedSupportOnce(
  Directory from,
  Directory to, {
  required bool moveIndexSiblings,
  Directory? unregisteredSupport,
  bool sharedSource = false,
}) {
  final key = '$moveIndexSiblings\u0000${from.path}\u0000${to.path}';
  final existing = _sharedSupportMigrations[key];
  if (existing != null) return existing;
  late final Future<void> migration;
  migration = serializeCacheSupportMutation(
    'shared-support-migration',
    () async {
      try {
        // Record the source before moving anything. A restart can change XDG
        // even between the last successful copy and its source deletion.
        File? pendingMove;
        if (unregisteredSupport != null &&
            !p.equals(from.path, to.path) &&
            await from.exists()) {
          await _createRestrictedDirectory(to.path);
          final registry = await _validatedRootRegistry(
            to,
            _pendingMovesName,
            create: true,
          );
          pendingMove = await _writeSupportRootRecord(
            registry!,
            jsonEncode({
              'source': p.normalize(unregisteredSupport.path),
              'resolved': p.normalize(from.path),
              if (sharedSource) 'shared': true,
            }),
          );
        }
        await _removeSharedSupportMigrationMarker(to);
        final result = await _migrateSharedSupport(
          from,
          to,
          moveIndexSiblings: moveIndexSiblings,
          sharedSource: sharedSource,
        );
        if (!result.boardsComplete) {
          logCacheFailure(
            'shared cache migration incomplete '
            'root=${redactDiagnostic(from.path)} reason=one or more entries were rejected',
            error: StateError('Shared cache migration was incomplete'),
            stackTrace: StackTrace.current,
          );
          throw CacheSupportMigrationException(
            cause: RedactedCacheCause(
              StateError('Shared cache migration was incomplete'),
              StackTrace.current,
            ),
          );
        }
        if (!result.imagesComplete) {
          logCacheFailure(
            'shared image cache migration incomplete '
            'root=${redactDiagnostic(from.path)} reason=one or more entries were rejected',
            error: StateError('Shared image cache migration was incomplete'),
            stackTrace: StackTrace.current,
          );
          // Keep offline boards available if the remaining images are safe.
          // Leave the marker absent so a later preparation retries the move.
          try {
            await _restrictRemainingImages(from);
          } catch (error, stackTrace) {
            throw CacheSupportMigrationException(
              cause: RedactedCacheCause(error, stackTrace),
            );
          }
          _sharedSupportMigrations.remove(key);
          return;
        }
        await _writeSharedSupportMigrationMarker(to, from);
        try {
          await pendingMove?.delete();
          await _retireMigratedSupportRoot(from);
        } catch (error, stackTrace) {
          // A registry failure must not block the migrated offline cache.
          // Purge still validates every remaining record and fails closed.
          logCacheFailure(
            'migrated cache support record could not be retired',
            error: error,
            stackTrace: stackTrace,
          );
        }
      } catch (_) {
        if (identical(_sharedSupportMigrations[key], migration)) {
          _sharedSupportMigrations.remove(key);
        }
        rethrow;
      }
    },
  );
  _sharedSupportMigrations[key] = migration;
  return migration;
}

Future<void> _restrictRemainingImages(Directory source) async {
  await for (final entry in source.list(followLinks: false)) {
    final name = p.basename(entry.path);
    if (entry is Directory && _legacyImageNamespace.hasMatch(name)) {
      await _restrictExistingOwnedCacheTree(entry);
    } else if (entry is File && _legacyImageIndex.hasMatch(name)) {
      final owned = await _entriesOwnedByCurrentUser([entry.path]);
      if (owned == null) {
        throw FileSystemException(
          'Image index ownership could not be verified',
          entry.path,
        );
      }
      if (owned.contains(entry.path)) await restrictCacheFile(entry.path);
    }
  }
}

Future<bool> _hasSuccessfulSharedSupportMigration(
  Directory support,
  Directory source,
) async {
  final marker = File(p.join(support.path, _sharedSupportMigrationMarker));
  if (await FileSystemEntity.type(marker.path, followLinks: false) !=
      FileSystemEntityType.file) {
    return false;
  }
  await restrictCacheFile(marker.path);
  try {
    return await marker.readAsString() ==
        _sharedSupportMigrationMarkerContentsFor(source);
  } on FileSystemException catch (error, stackTrace) {
    logCacheFailure(
      'shared cache migration marker could not be read',
      error: error,
      stackTrace: stackTrace,
    );
    return false;
  }
}

Future<void> _removeSharedSupportMigrationMarker(Directory support) async {
  final marker = File(p.join(support.path, _sharedSupportMigrationMarker));
  final type = await FileSystemEntity.type(marker.path, followLinks: false);
  if (type == FileSystemEntityType.notFound) return;
  if (type != FileSystemEntityType.file && type != FileSystemEntityType.link) {
    throw FileSystemException(
      'Unexpected cache migration marker type',
      marker.path,
    );
  }
  await marker.delete();
  if (await FileSystemEntity.type(marker.path, followLinks: false) !=
      FileSystemEntityType.notFound) {
    throw FileSystemException('Cache migration marker remains', marker.path);
  }
}

Future<void> _writeSharedSupportMigrationMarker(
  Directory support,
  Directory source,
) async {
  await _createRestrictedDirectory(support.path);
  await writeCacheFile(
    File(p.join(support.path, _sharedSupportMigrationMarker)),
    _sharedSupportMigrationMarkerContentsFor(source),
  );
}

String _sharedSupportMigrationMarkerContentsFor(Directory source) =>
    'source:${sha256.convert(utf8.encode(p.normalize(source.path)))}';

/// Moves legacy cache entries from the support directory [from] into [to]. A
/// symlink at [from] is resolved before migration. Invalidation roots move
/// before envelopes; every source entry must be owned by the current user;
/// marker files are verified before their source roots are removed. Verified
/// current image cache entries move to the fallback; links are never followed.
///
/// A board migration failure blocks this preparation. Images that could not
/// move must be restricted before use. Later preparations retry either failure.
Future<_SharedSupportMigrationResult> _migrateSharedSupport(
  Directory from,
  Directory to, {
  required bool moveIndexSiblings,
  required bool sharedSource,
}) async {
  var sourceRoot = from.path;
  try {
    final resolvedFrom = await _resolveLinks(from.path);
    sourceRoot = resolvedFrom;
    final resolvedTo = await _resolveLinks(to.path);
    if (p.equals(resolvedFrom, resolvedTo) ||
        await _isSharedTemporaryRoot(resolvedFrom)) {
      return const _SharedSupportMigrationResult(
        boardsComplete: true,
        imagesComplete: true,
      );
    }
    final source = Directory(resolvedFrom);
    final type = await FileSystemEntity.type(source.path, followLinks: false);
    if (type != FileSystemEntityType.directory) {
      return const _SharedSupportMigrationResult(
        boardsComplete: true,
        imagesComplete: true,
      );
    }
    // Created owner-only here, so the directories beneath it are not made under
    // a base that was left at the default mode.
    await _createRestrictedDirectory(to.path);
    if (!sharedSource) {
      await _restrictPrivateGroupCacheDirectory(
        source.path,
        ownershipVerified: false,
      );
    }
    final entries = await source.list(followLinks: false).toList();
    var boardsComplete = true;
    var imagesComplete = true;
    var markersComplete = true;
    // Invalidation and deletion markers must arrive before their envelopes.
    // Any uncertainty here keeps the envelope root in the shared source, and
    // the failed preparation prevents offline reads from reaching fallback.
    for (final name in _markerBoardRoots) {
      final path = p.join(source.path, name);
      try {
        final type = await FileSystemEntity.type(path, followLinks: false);
        if (type == FileSystemEntityType.notFound) continue;
        if (type != FileSystemEntityType.directory ||
            !await _moveBoardRoot(
              path,
              to,
              requireAllEntriesSafe: true,
              verifyCopiedFiles: true,
            )) {
          boardsComplete = false;
          markersComplete = false;
          if (type != FileSystemEntityType.directory) {
            _logSharedBoardRootRejection(
              path,
              'expected a directory, found $type',
              entryPath: path,
            );
          }
        }
      } catch (error, stackTrace) {
        boardsComplete = false;
        markersComplete = false;
        logCacheFailure(
          'shared cache invalidation not migrated '
          'root=${redactDiagnostic(path)} reason=migration threw',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }
    // Each image directory path is a prefix of its indexes, so sorting puts
    // it first. A lookup can drop rows for files that failed to copy.
    entries.sort((a, b) => a.path.compareTo(b.path));
    final pendingImages = <String>{};
    for (final entry in entries) {
      final name = p.basename(entry.path);
      if (_markerBoardRoots.contains(name)) continue;
      if (_legacyImageNamespace.hasMatch(name)) pendingImages.add(name);
      try {
        final entryType = await FileSystemEntity.type(
          entry.path,
          followLinks: false,
        );
        if (_isLegacyImageCacheEntry(name, entryType)) {
          // Only a private root that purge can rediscover may keep archives
          // and abandoned writes after the active index moves.
          if (!moveIndexSiblings && name.contains('.json.')) continue;
          try {
            if (entryType == FileSystemEntityType.link) {
              await legacySharedCacheEntryDelete(entry.path);
              pendingImages.remove(name);
            } else if (entryType == FileSystemEntityType.directory) {
              if (await _moveBoardRoot(
                entry.path,
                to,
                verifyCopiedFiles: true,
              )) {
                pendingImages.remove(name);
              } else {
                imagesComplete = false;
              }
            } else if (pendingImages.contains(name.split('.').first) ||
                !await _moveSharedImageCacheFile(entry.path, to)) {
              imagesComplete = false;
            }
          } catch (error, stackTrace) {
            logCacheFailure(
              'shared image cache entry not migrated',
              error: error,
              stackTrace: stackTrace,
            );
            imagesComplete = false;
          }
        } else if (name == _envelopeBoardRoot &&
            entryType == FileSystemEntityType.directory) {
          if (markersComplete) {
            if (!await _moveBoardRoot(entry.path, to)) boardsComplete = false;
          } else {
            boardsComplete = false;
            _logSharedBoardRootRejection(
              entry.path,
              'invalidation marker migration was rejected',
            );
          }
        } else if (name == _envelopeBoardRoot &&
            entryType != FileSystemEntityType.notFound) {
          boardsComplete = false;
          _logSharedBoardRootRejection(
            entry.path,
            'expected a directory, found $entryType',
            entryPath: entry.path,
          );
        }
      } catch (error, stackTrace) {
        if (name == _envelopeBoardRoot || _markerBoardRoots.contains(name)) {
          boardsComplete = false;
        } else if (_isLegacyImageCacheEntry(
          name,
          await FileSystemEntity.type(entry.path, followLinks: false),
        )) {
          imagesComplete = false;
        }
        logCacheFailure(
          'shared cache entry not migrated '
          'root=${redactDiagnostic(entry.path)} reason=migration threw',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }
    return _SharedSupportMigrationResult(
      boardsComplete: boardsComplete,
      imagesComplete: imagesComplete,
    );
  } catch (error, stackTrace) {
    logCacheFailure(
      'shared cache migration failed '
      'root=${redactDiagnostic(sourceRoot)} reason=migration threw',
      error: error,
      stackTrace: stackTrace,
    );
    return const _SharedSupportMigrationResult(
      boardsComplete: false,
      imagesComplete: false,
    );
  }
}

Future<bool> _isSharedTemporaryRoot(String path) async {
  for (final root in _sharedTemporaryRoots) {
    if (p.equals(path, await _resolveLinks(root))) return true;
  }
  return false;
}

/// Exact board roots and valid image namespace and index names from earlier
/// builds.
const _envelopeBoardRoot = 'envelope_cache';
const _markerBoardRoots = {
  'envelope_cache_invalidations',
  'envelope_cache_delete_intents',
  'envelope_cache_fail_closed',
};
const _boardCacheRoots = {_envelopeBoardRoot, ..._markerBoardRoots};
const _cacheTreeSweepMarkerName = '.cache-permissions-sweep-v1';
const _cacheTreeSweepMarkerContents = 'complete';
const _legacyOwnerOnlyTreeMarkerName = '.owner-only';
const _bucketPreparationMarkerPrefix = '.prepared-';
final _legacyImageNamespace = RegExp(r'^planka-images-[0-9a-f]{64}$');
final _legacyImageSidecar = RegExp(
  r'^planka-images-[0-9a-f]{64}\.db-(?:journal|wal|shm)$',
);
const _cacheTemporary = r'[0-9]+\.[0-9]+\.tmp';
const _temporarySuffixes = '(?:\\.$_cacheTemporary)+';
const _sqliteIndex = r'\.db(?:-(?:journal|wal|shm))?';
// Older migrations appended another temporary suffix when copying a
// sibling. Keep those interrupted copies discoverable by a cold purge.
const _jsonIndexSibling =
    '(?:$_cacheTemporary|corrupt-[0-9]+(?:-[0-9]+)?)'
    '(?:\\.$_cacheTemporary)*';

RegExp imageIndexSiblingPattern(String namespace) =>
    RegExp('^${RegExp.escape(namespace)}\\.json\\.$_jsonIndexSibling\$');

RegExp sqliteIndexTemporaryPattern(String namespace) =>
    RegExp('^${RegExp.escape(namespace)}$_sqliteIndex$_temporarySuffixes\$');

final _legacyImageIndex = RegExp(
  '^planka-images-[0-9a-f]{64}(?:\\.json(?:\\.$_jsonIndexSibling)?'
  '|$_sqliteIndex(?:$_temporarySuffixes)?)\$',
);
final _legacyBoardWriteTemporary = RegExp(
  '^([A-Za-z0-9_-]+={0,2})\\.json$_temporarySuffixes\$',
);
final _boundedBoardWriteTemporary = RegExp(
  '^\\.account-([0-9a-f]{64})$_temporarySuffixes\$',
);
final _trailingTemporarySuffixes = RegExp('$_temporarySuffixes\$');
const _maxCacheFilenameBytes = 255;

bool _isLegacyImageCacheEntry(String name, FileSystemEntityType type) =>
    (type == FileSystemEntityType.directory &&
        _legacyImageNamespace.hasMatch(name)) ||
    ((type == FileSystemEntityType.file || type == FileSystemEntityType.link) &&
        _legacyImageIndex.hasMatch(name)) ||
    (type == FileSystemEntityType.link && _legacyImageNamespace.hasMatch(name));

/// Replaced in tests to model an unremovable legacy shared cache entry.
Future<void> Function(String path) legacySharedCacheEntryDelete =
    deleteOwnedLegacyCacheEntry;

Future<bool> _moveBoardRoot(
  String rootPath,
  Directory to, {
  bool requireAllEntriesSafe = false,
  bool verifyCopiedFiles = false,
}) async {
  final directories = <String>[];
  final files = <String>[];
  String? unsupportedEntry;
  final links = <String>[];
  final rootOwnership = await _entriesOwnedByCurrentUser([rootPath]);
  if (rootOwnership == null || !rootOwnership.contains(rootPath)) {
    _logSharedBoardRootRejection(
      rootPath,
      rootOwnership == null
          ? 'directory ownership could not be verified'
          : 'directory is not owned by the current user',
      entryPath: rootPath,
    );
    return false;
  }

  Future<bool> collectOwnedEntries(String directoryPath) async {
    final entries = await Directory(
      directoryPath,
    ).list(followLinks: false).toList();
    final paths = entries.map((entry) => entry.path).toList();
    final owned = await _entriesOwnedByCurrentUser(paths);
    if (owned == null) {
      _logSharedBoardRootRejection(
        rootPath,
        'entry ownership could not be verified',
        entryPath: directoryPath,
      );
      return false;
    }
    for (final entry in entries) {
      if (!owned.contains(entry.path)) {
        _logSharedBoardRootRejection(
          rootPath,
          'entry is not owned by the current user',
          entryPath: entry.path,
        );
        return false;
      }
    }
    for (final entry in entries) {
      if (entry is Directory) {
        directories.add(entry.path);
        if (!await collectOwnedEntries(entry.path)) return false;
      } else if (entry is File) {
        files.add(entry.path);
      } else if (entry is Link) {
        links.add(entry.path);
      } else {
        unsupportedEntry ??= entry.path;
      }
    }
    return true;
  }

  if (!await collectOwnedEntries(rootPath)) return false;
  if (unsupportedEntry != null) {
    _logSharedBoardRootRejection(
      rootPath,
      'unsupported filesystem entry',
      entryPath: unsupportedEntry,
    );
    return false;
  }
  if (requireAllEntriesSafe && links.isNotEmpty) {
    _logSharedBoardRootRejection(
      rootPath,
      'symbolic links are not allowed in marker roots',
      entryPath: links.first,
    );
    return false;
  }
  for (final link in links) {
    try {
      await deleteOwnedLegacyCacheEntry(link);
    } catch (error, stackTrace) {
      logCacheFailure(
        'shared cache link not removed '
        'root=${redactDiagnostic(rootPath)} entry=${redactDiagnostic(link)}',
        error: error,
        stackTrace: stackTrace,
      );
      return false;
    }
  }
  final destination = p.join(to.path, p.basename(rootPath));
  await _createRestrictedDirectory(destination);
  directories.sort();
  for (final directory in directories) {
    await _createRestrictedDirectory(
      p.join(destination, p.relative(directory, from: rootPath)),
    );
  }
  for (final file in files) {
    final target = p.join(destination, p.relative(file, from: rootPath));
    final targetType = await FileSystemEntity.type(target, followLinks: false);
    if (targetType != FileSystemEntityType.notFound) {
      if (targetType != FileSystemEntityType.file) {
        _logSharedBoardRootRejection(
          rootPath,
          'destination entry is not a regular file',
          entryPath: file,
        );
        return false;
      }
      if (verifyCopiedFiles &&
          !await _sameFileBytes(File(file), File(target))) {
        _logSharedBoardRootRejection(
          rootPath,
          'destination contents differ',
          entryPath: file,
        );
        return false;
      }
      continue;
    }
    await writeCacheBytes(
      File(target),
      await cacheSharedSupportMigrationReadBytes(File(file)),
    );
    if (verifyCopiedFiles && !await _sameFileBytes(File(file), File(target))) {
      _logSharedBoardRootRejection(
        rootPath,
        'copied contents differ',
        entryPath: file,
      );
      return false;
    }
  }
  try {
    await deleteOwnedLegacyCacheEntry(rootPath);
  } catch (error, stackTrace) {
    logCacheFailure(
      'shared cache source not removed '
      'root=${redactDiagnostic(rootPath)}',
      error: error,
      stackTrace: stackTrace,
    );
    return false;
  }
  if (await Directory(rootPath).exists()) {
    _logSharedBoardRootRejection(rootPath, 'source root remains after move');
    return false;
  }
  return true;
}

typedef ImageIndexImport = void Function(List<ParsedCacheIndexEntry>);
final _openImageIndexes = <String, Set<ImageIndexImport>>{};

/// Subscribe while opening the JSON index inside the support mutation queue.
/// A retry can recover rows after the repository loaded an empty fallback.
VoidCallback watchImageIndexImports(
  String path,
  ImageIndexImport importRows,
) {
  final listeners = _openImageIndexes.putIfAbsent(path, () => {});
  listeners.add(importRows);
  return () {
    listeners.remove(importRows);
    if (listeners.isEmpty) _openImageIndexes.remove(path);
  };
}

void _publishImageIndexRows(String path, List<ParsedCacheIndexEntry> rows) {
  final listeners = _openImageIndexes[path];
  if (listeners == null) return;
  for (final importRows in listeners) {
    importRows(rows);
  }
}

Future<bool> _moveSharedImageCacheFile(String sourcePath, Directory to) async {
  final owned = await _entriesOwnedByCurrentUser([sourcePath]);
  if (owned == null || !owned.contains(sourcePath)) {
    logCacheFailure(
      'shared image cache entry not migrated '
      'path=${redactDiagnostic(sourcePath)} reason=ownership could not be verified',
      error: StateError('Image cache entry ownership could not be verified'),
      stackTrace: StackTrace.current,
    );
    return false;
  }
  final source = File(sourcePath);
  final target = File(p.join(to.path, p.basename(sourcePath)));
  final targetType = await FileSystemEntity.type(
    target.path,
    followLinks: false,
  );
  if (targetType != FileSystemEntityType.notFound &&
      targetType != FileSystemEntityType.file) {
    _logSharedBoardRootRejection(
      sourcePath,
      'image index destination is not a regular file',
      entryPath: target.path,
    );
    return false;
  }
  var reconciled = false;
  if (targetType == FileSystemEntityType.notFound) {
    await writeCacheBytes(
      target,
      await cacheSharedSupportMigrationReadBytes(source),
    );
  } else if (await _sameFileBytes(source, target)) {
    await restrictCacheFile(target.path);
  } else if (p.basename(sourcePath).endsWith('.json')) {
    if (!await _reconcileSharedImageIndexes(source, target)) {
      _logSharedBoardRootRejection(
        sourcePath,
        'image index contents could not be reconciled',
        entryPath: target.path,
      );
      return false;
    }
    reconciled = true;
  } else {
    _logSharedBoardRootRejection(
      sourcePath,
      'image index destination contents differ',
      entryPath: target.path,
    );
    return false;
  }
  if (!reconciled && !await _sameFileBytes(source, target)) {
    _logSharedBoardRootRejection(
      sourcePath,
      'image index destination contents differ',
      entryPath: target.path,
    );
    return false;
  }
  // Publish recovered rows before removing their last source copy. Saves
  // queued during migration will take their snapshots after this import.
  if (!reconciled && _openImageIndexes.containsKey(target.path)) {
    final rows = jsonDecode(await target.readAsString()) as List<dynamic>;
    _publishImageIndexRows(target.path, parseCacheIndexEntries(rows));
  }
  try {
    await legacySharedCacheEntryDelete(sourcePath);
  } catch (error, stackTrace) {
    logCacheFailure(
      'legacy image cache entry not removed '
      'path=${redactDiagnostic(sourcePath)}',
      error: error,
      stackTrace: stackTrace,
    );
    return false;
  }
  if (await FileSystemEntity.type(sourcePath, followLinks: false) !=
      FileSystemEntityType.notFound) {
    logCacheFailure(
      'shared image cache source remains '
      'path=${redactDiagnostic(sourcePath)}',
      error: StateError('Image cache source remains after migration'),
      stackTrace: StackTrace.current,
    );
    return false;
  }
  return true;
}

Future<bool> _reconcileSharedImageIndexes(File source, File target) async {
  final List<dynamic> sourceEntries;
  final List<dynamic> targetEntries;
  try {
    final decodedSource = jsonDecode(await source.readAsString());
    final decodedTarget = jsonDecode(await target.readAsString());
    if (decodedSource is! List<dynamic> || decodedTarget is! List<dynamic>) {
      return false;
    }
    sourceEntries = decodedSource;
    targetEntries = decodedTarget;
  } on Object catch (error, stackTrace) {
    logCacheFailure(
      'shared image cache indexes could not be parsed '
      'path=${redactDiagnostic(source.path)}',
      error: redactDiagnostic(error),
      stackTrace: stackTrace,
    );
    return false;
  }

  final imported = parseCacheIndexEntries(sourceEntries);
  final entriesByKey = <String, Map<String, dynamic>>{};
  for (final entry in [
    ...imported,
    ...parseCacheIndexEntries(targetEntries),
  ]) {
    entriesByKey[entry.cacheObject.key] = entry.json;
  }
  final entries = entriesByKey.values.toList();
  for (var index = 0; index < entries.length; index++) {
    entries[index]['_id'] = index + 1;
  }
  final reconciled = jsonEncode(entries);
  await writeCacheFile(target, reconciled);
  if (await target.readAsString() != reconciled) return false;
  _publishImageIndexRows(target.path, imported);
  return true;
}

void _logSharedBoardRootRejection(
  String rootPath,
  String reason, {
  String? entryPath,
}) {
  final entry = entryPath == null
      ? ''
      : ' entry=${redactDiagnostic(entryPath)}';
  logCacheFailure(
    'shared cache migration rejected '
    'root=${redactDiagnostic(rootPath)}$entry reason=$reason',
  );
}

Future<bool> _sameFileBytes(File left, File right) async {
  final leftBytes = await left.readAsBytes();
  final rightBytes = await right.readAsBytes();
  if (leftBytes.length != rightBytes.length) return false;
  for (var i = 0; i < leftBytes.length; i++) {
    if (leftBytes[i] != rightBytes[i]) return false;
  }
  return true;
}

/// Removes [accountId]'s envelope buckets from known support locations and the
/// private fallback. Account removal calls this before normal directory
/// preparation, so a failed earlier migration cannot leave revived data.
Future<void> purgeLegacyBoardCache(String accountId) =>
    serializeCacheSupportMutation('legacy-board-purge', () {
      return _purgeLegacyBoardCache(accountId);
    });

Future<void> _purgeLegacyBoardCache(String accountId) async {
  final bucket = 'account-${sha256.convert(utf8.encode(accountId))}';
  Object? firstFailure;
  StackTrace? firstFailureStack;
  final bases = <String>{..._ownershipCheckedCacheSupportDirectories};
  try {
    bases.addAll(
      (await cacheSupportDirectoriesForPurge()).map(
        (directory) => directory.path,
      ),
    );
  } catch (error, stackTrace) {
    logCacheFailure(
      'legacy board cache locations could not be resolved',
      error: error,
      stackTrace: stackTrace,
    );
    firstFailure ??= error;
    firstFailureStack ??= stackTrace;
  }
  for (final base in bases) {
    final ownershipChecked = _ownershipCheckedCacheSupportDirectories.contains(
      base,
    );
    try {
      final resolved = await _resolveLinks(base);
      if (await _isSharedTemporaryRoot(resolved)) continue;
      if (await FileSystemEntity.type(base, followLinks: false) !=
          FileSystemEntityType.directory) {
        continue;
      }
      for (final rootName in _boardCacheRoots) {
        final root = Directory(p.join(base, rootName));
        if (await FileSystemEntity.type(root.path, followLinks: false) !=
            FileSystemEntityType.directory) {
          continue;
        }
        for (final target in [
          p.join(root.path, bucket),
          p.join(root.path, '.prepared-$bucket'),
        ]) {
          try {
            await _removeLegacyAccountTarget(
              target,
              ownershipChecked,
              allowDirectory: p.basename(target) == bucket,
            );
          } catch (error, stackTrace) {
            _logLegacyBoardCachePurgeFailure(target, error, stackTrace);
            firstFailure ??= error;
            firstFailureStack ??= stackTrace;
          }
        }
        if (rootName != _envelopeBoardRoot) continue;
        await for (final entry in root.list(followLinks: false)) {
          final name = p.basename(entry.path);
          final boundedTemporaryMatch = _boundedBoardWriteTemporary
              .firstMatch(name);
          if (boundedTemporaryMatch != null) {
            if (boundedTemporaryMatch.group(1) !=
                bucket.substring('account-'.length)) {
              continue;
            }
            try {
              await _removeLegacyAccountTarget(entry.path, ownershipChecked);
            } catch (error, stackTrace) {
              _logLegacyBoardCachePurgeFailure(entry.path, error, stackTrace);
              firstFailure ??= error;
              firstFailureStack ??= stackTrace;
            }
            continue;
          }
          final temporaryMatch = _legacyBoardWriteTemporary.firstMatch(name);
          final encodedKey = name.endsWith('.json')
              ? name.substring(0, name.length - 5)
              : temporaryMatch?.group(1);
          if (encodedKey == null) continue;
          try {
            final key = utf8.decode(base64Url.decode(encodedKey));
            if (!key.startsWith('$accountId-')) continue;
            await _removeLegacyAccountTarget(entry.path, ownershipChecked);
          } on FormatException {
            debugPrint(
              'legacy board cache filename could not be decoded: '
              '${redactDiagnostic(name)}',
            );
            continue;
          } catch (error, stackTrace) {
            _logLegacyBoardCachePurgeFailure(entry.path, error, stackTrace);
            firstFailure ??= error;
            firstFailureStack ??= stackTrace;
          }
        }
      }
    } catch (error, stackTrace) {
      _logLegacyBoardCachePurgeFailure(base, error, stackTrace);
      firstFailure ??= error;
      firstFailureStack ??= stackTrace;
    }
  }
  if (firstFailure != null) {
    Error.throwWithStackTrace(
      firstFailure,
      firstFailureStack ?? StackTrace.current,
    );
  }
}

void _logLegacyBoardCachePurgeFailure(
  String path,
  Object error,
  StackTrace stackTrace,
) {
  logCacheFailure(
    'legacy board cache entry not removed at ${redactDiagnostic(path)}',
    error: error,
    stackTrace: stackTrace,
  );
}

Future<void> _removeLegacyAccountTarget(
  String path,
  bool ownershipChecked, {
  bool allowDirectory = false,
}) async {
  final type = await FileSystemEntity.type(path, followLinks: false);
  if (type == FileSystemEntityType.notFound) return;
  if (type == FileSystemEntityType.directory && !allowDirectory) {
    throw FileSystemException(
      'Unexpected directory at a legacy cache file target',
      path,
    );
  }
  if (ownershipChecked) {
    await legacySharedCacheEntryDelete(path);
  } else {
    await _removeWithoutFollowing(path);
  }
  if (await FileSystemEntity.type(path, followLinks: false) !=
      FileSystemEntityType.notFound) {
    throw FileSystemException('Cache purge target remains', path);
  }
}

Future<void> _createRestrictedDirectory(String path) async {
  await Directory(path).create(recursive: true);
  await restrictCacheDirectory(path);
}

// Keep each ownership subprocess bounded by path count and argument size.
const _ownershipBatchSize = 64;
const _ownershipBatchMaxPathBytes = 32 * 1024;

/// Returns entries owned by the current user, or null if verification failed.
/// Only a deletion parent can also belong to root. Cache entries themselves
/// must always belong to the current user.
Future<Set<String>?> _entriesOwnedByCurrentUser(
  List<String> paths, {
  bool allowRoot = false,
}) async {
  final owned = <String>{};
  if (paths.isEmpty) return owned;
  final idArguments = ['-u'];
  final ProcessResult id;
  try {
    id = await cacheOwnershipProcess('id', idArguments);
  } catch (error, stackTrace) {
    logCacheFailure(
      'legacy cache ownership check failed',
      error: error,
      stackTrace: stackTrace,
    );
    return null;
  }
  if (id.exitCode != 0) {
    _logOwnershipProcessFailure('id', idArguments, id);
    return null;
  }
  final uid = (id.stdout as String).trim();
  if (!RegExp(r'^\d+$').hasMatch(uid)) {
    logCacheFailure(
      'legacy cache ownership check failed',
      error: StateError('id -u returned an invalid user id'),
      stackTrace: StackTrace.current,
    );
    return null;
  }

  final isMacOS = cachePlatformName() == 'macos';
  var batchStart = 0;
  while (batchStart < paths.length) {
    var batchEnd = batchStart;
    var batchPathBytes = 0;
    while (batchEnd < paths.length &&
        batchEnd - batchStart < _ownershipBatchSize) {
      final pathBytes = utf8.encode(paths[batchEnd]).length;
      if (pathBytes > _ownershipBatchMaxPathBytes) {
        logCacheFailure(
          'legacy cache ownership check failed',
          error: StateError(
            'cache ownership path exceeds the stat batch limit',
          ),
          stackTrace: StackTrace.current,
        );
        return null;
      }
      if (batchEnd > batchStart &&
          batchPathBytes + pathBytes > _ownershipBatchMaxPathBytes) {
        break;
      }
      batchPathBytes += pathBytes;
      batchEnd++;
    }
    final batch = paths.sublist(batchStart, batchEnd);
    final arguments = isMacOS
        ? ['-f', '%u', ...batch]
        : ['-c', '%u', '--', ...batch];
    final ProcessResult stat;
    try {
      stat = await cacheOwnershipProcess('stat', arguments);
    } catch (error, stackTrace) {
      logCacheFailure(
        'legacy cache ownership check failed',
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    }
    if (stat.exitCode != 0) {
      _logOwnershipProcessFailure('stat', arguments, stat);
      return null;
    }
    final owners = const LineSplitter().convert(stat.stdout as String);
    final hasInvalidOwner = owners.any(
      (owner) => !RegExp(r'^\d+$').hasMatch(owner),
    );
    if (owners.length != batch.length || hasInvalidOwner) {
      logCacheFailure(
        'legacy cache ownership check failed',
        error: StateError('stat returned an invalid owner list'),
        stackTrace: StackTrace.current,
      );
      return null;
    }
    for (var index = 0; index < batch.length; index++) {
      if (owners[index] == uid || (allowRoot && owners[index] == '0')) {
        owned.add(batch[index]);
      }
    }
    batchStart = batchEnd;
  }
  return owned;
}

/// Older Linux installs may have created app directories with a 0002 umask.
/// Only repair an owned directory with a verified single-user group. Never
/// change the permissions of TMPDIR itself.
Future<void> _restrictPrivateGroupCacheDirectory(
  String path, {
  required bool ownershipVerified,
}) async {
  if (cachePlatformName() != 'linux') return;
  final mode = (await FileStat.stat(path)).mode;
  if ((mode & 0x10) == 0 || (mode & 0x2) != 0) return;
  if (!ownershipVerified) {
    final owned = await _entriesOwnedByCurrentUser([path]);
    if (owned == null || !owned.contains(path)) return;
  }
  final reason = await _directoryGroupRejection(
    path,
    await _primaryGroupName(),
  );
  if (reason != null) return;
  await restrictCacheDirectory(path);
}

/// A writable parent lets other users replace an entry between the ownership
/// check and deletion. The sticky bit protects our entries only when the
/// directory itself belongs to us or root.
Future<void> _checkLegacyDeletionParent(
  String directory, {
  required bool ownershipVerified,
}) async {
  const groupOrOtherWrite = 0x12;
  const sticky = 0x200;
  final stat = await FileStat.stat(directory);
  if (stat.type != FileSystemEntityType.directory ||
      await FileSystemEntity.type(directory, followLinks: false) !=
          FileSystemEntityType.directory ||
      ((stat.mode & groupOrOtherWrite) != 0 && (stat.mode & sticky) == 0)) {
    _logLegacyCacheEntryRejection(directory, 'unsafe parent directory');
    throw FileSystemException('Unsafe legacy cache parent', directory);
  }
  if (ownershipVerified) return;
  final trusted = await _entriesOwnedByCurrentUser([
    directory,
  ], allowRoot: true);
  if (trusted == null || !trusted.contains(directory)) {
    _logLegacyCacheEntryRejection(directory, 'untrusted parent owner');
    throw FileSystemException('Untrusted legacy cache parent', directory);
  }
}

/// Deletes a legacy cache entry only when each node is owned by this user.
/// Directories are checked before listing them, and each set of children is
/// checked before recursing, so shared temporary roots are never walked through
/// another user's directory.
Future<void> deleteOwnedLegacyCacheEntry(
  String path, {
  bool allowDirectory = true,
}) async {
  if (await FileSystemEntity.type(path, followLinks: false) ==
      FileSystemEntityType.notFound) {
    return;
  }
  await _checkLegacyDeletionParent(p.dirname(path), ownershipVerified: false);
  await _deleteOwnedLegacyCacheEntry(path, allowDirectory: allowDirectory);
}

Future<void> _deleteOwnedLegacyCacheEntry(
  String path, {
  bool ownershipVerified = false,
  FileSystemEntityType? expectedType,
  bool allowDirectory = true,
}) async {
  final type = await FileSystemEntity.type(path, followLinks: false);
  if (type == FileSystemEntityType.notFound) return;
  if ((!ownershipVerified || (expectedType != null && type != expectedType)) &&
      type != FileSystemEntityType.directory) {
    final owned = await _entriesOwnedByCurrentUser([path]);
    if (owned == null || !owned.contains(path)) {
      _logLegacyCacheEntryRejection(
        path,
        owned == null
            ? 'ownership could not be verified'
            : 'entry is not owned by the current user',
      );
      throw FileSystemException(
        'Legacy cache entry ownership was not verified',
        path,
      );
    }
  }

  switch (type) {
    case FileSystemEntityType.link:
      await Link(path).delete();
    case FileSystemEntityType.file:
      await File(path).delete();
    case FileSystemEntityType.directory:
      if (!allowDirectory) {
        throw FileSystemException(
          'Legacy cache entry is unexpectedly a directory',
          path,
        );
      }
      final ownedDirectory = await _entriesOwnedByCurrentUser([path]);
      if (ownedDirectory == null || !ownedDirectory.contains(path)) {
        _logLegacyCacheEntryRejection(
          path,
          ownedDirectory == null
              ? 'directory ownership could not be verified'
              : 'directory is not owned by the current user',
        );
        throw FileSystemException(
          'Legacy cache directory ownership was not verified',
          path,
        );
      }
      await _restrictPrivateGroupCacheDirectory(path, ownershipVerified: true);
      await _checkLegacyDeletionParent(path, ownershipVerified: true);
      final children = await Directory(path).list(followLinks: false).toList();
      final childPaths = children.map((child) => child.path).toList();
      final ownedChildren = await _entriesOwnedByCurrentUser(childPaths);
      if (ownedChildren == null) {
        _logLegacyCacheEntryRejection(
          path,
          'child ownership could not be verified',
        );
        throw FileSystemException(
          'Legacy cache child ownership was not verified',
          path,
        );
      }
      Object? firstFailure;
      StackTrace? firstFailureStack;
      for (final child in children) {
        if (!ownedChildren.contains(child.path)) {
          _logLegacyCacheEntryRejection(
            child.path,
            'entry is not owned by the current user',
          );
          firstFailure ??= FileSystemException(
            'Legacy cache entry is not owned by the current user',
            child.path,
          );
          firstFailureStack ??= StackTrace.current;
          continue;
        }
        try {
          await _deleteOwnedLegacyCacheEntry(
            child.path,
            ownershipVerified: true,
            expectedType: switch (child) {
              Directory() => FileSystemEntityType.directory,
              File() => FileSystemEntityType.file,
              Link() => FileSystemEntityType.link,
              _ => null,
            },
          );
        } catch (error, stackTrace) {
          firstFailure ??= error;
          firstFailureStack ??= stackTrace;
        }
      }
      if (firstFailure != null) {
        Error.throwWithStackTrace(
          firstFailure,
          firstFailureStack ?? StackTrace.current,
        );
      }
      await Directory(path).delete();
    default:
      _logLegacyCacheEntryRejection(path, 'unsupported filesystem entry');
      throw FileSystemException('Unsupported legacy cache entry', path);
  }

  if (await FileSystemEntity.type(path, followLinks: false) !=
      FileSystemEntityType.notFound) {
    throw FileSystemException('Legacy cache entry remains', path);
  }
}

void _logLegacyCacheEntryRejection(String path, String reason) {
  logCacheFailure(
    'legacy cache entry not removed '
    'path=${redactDiagnostic(path)} reason=$reason',
  );
}

void _logOwnershipProcessFailure(
  String executable,
  List<String> arguments,
  ProcessResult result,
) {
  logCacheFailure(
    'legacy cache ownership check failed',
    error: ProcessException(
      executable,
      arguments,
      result.stderr as String,
      result.exitCode,
    ),
    stackTrace: StackTrace.current,
  );
}

/// Removes [path] by its own type. A link is removed, never followed.
Future<void> _removeWithoutFollowing(String path) async {
  switch (await FileSystemEntity.type(path, followLinks: false)) {
    case FileSystemEntityType.link:
      await Link(path).delete();
    case FileSystemEntityType.directory:
      await Directory(path).delete(recursive: true);
    case FileSystemEntityType.file:
      await File(path).delete();
    default:
      break;
  }
}

/// A cache entry could not be made owner-only, or is not the kind of entry the
/// cache expects. Its cause is retained only after redaction.
///
/// It is not a [StateError]: that type marks programmer errors, and a
/// `catch (StateError)` must not swallow a permission failure. The message is
/// redacted here so no caller can leak a path or chmod output through it.
sealed class CachePermissionException implements Exception {
  CachePermissionException._(String message, {this.cause})
    : message = redactDiagnostic(message);

  final String message;
  final RedactedCacheCause? cause;

  @override
  String toString() => cause == null
      ? 'CachePermissionException: $message'
      : 'CachePermissionException: $message ($cause)';
}

/// A general cache permission failure without a more specific subtype.
final class CachePermissionFailure extends CachePermissionException {
  CachePermissionFailure(String message, {RedactedCacheCause? cause})
    : super._(message, cause: cause);
}

/// A POSIX syscall failed while creating an owner-only cache file.
final class CacheFileCreationException extends CachePermissionException {
  CacheFileCreationException({
    required String path,
    required this.operation,
    required this.errorCode,
  }) : super._(
         'Owner-only cache file setup failed during $operation at '
         '${redactDiagnostic(path)} (errno $errorCode)',
         cause: RedactedCacheCause(
           _CacheFileSyscallFailure(operation, errorCode),
           StackTrace.current,
         ),
       );

  final String operation;
  final int errorCode;
}

final class CacheSupportMigrationException extends CachePermissionException {
  CacheSupportMigrationException({RedactedCacheCause? cause})
    : super._(
        'Shared cache migration could not verify all cache entries',
        cause: cause,
      );
}

const _ownerDirectoryMode = 0x1C0; // 0700
const _ownerFileMode = 0x180; // 0600
const _permissionBits = 0x1FF;

typedef _OpenCacheFileNative = ffi.Int32 Function(
  ffi.Pointer<Utf8>,
  ffi.Int32,
  ffi.VarArgs<(ffi.Uint32,)>,
);
typedef _OpenCacheFileDart = int Function(ffi.Pointer<Utf8>, int, int);
typedef _FchmodCacheFileNative = ffi.Int32 Function(ffi.Int32, ffi.Uint32);
typedef _FchmodCacheFileDart = int Function(int, int);
typedef _CloseCacheFileNative = ffi.Int32 Function(ffi.Int32);
typedef _CloseCacheFileDart = int Function(int);
typedef _ErrnoLocationNative = ffi.Pointer<ffi.Int32> Function();
typedef _ErrnoLocationDart = ffi.Pointer<ffi.Int32> Function();

typedef CacheFileOpenCall = int Function(String path, int flags, int mode);
typedef CacheFileFchmodCall = int Function(int descriptor, int mode);
typedef CacheFileCloseCall = int Function(int descriptor);
typedef CacheFileErrnoCall = int Function();

/// POSIX syscalls used by owner-only file creation, replaceable by tests.
@visibleForTesting
class CacheFileSyscallOverrides {
  const CacheFileSyscallOverrides({
    required this.open,
    required this.fchmod,
    required this.close,
    required this.errno,
  });

  final CacheFileOpenCall open;
  final CacheFileFchmodCall fchmod;
  final CacheFileCloseCall close;
  final CacheFileErrnoCall errno;
}

final ffi.DynamicLibrary _cachePosixLibrary = ffi.DynamicLibrary.open(
  Platform.isMacOS ? '/usr/lib/libSystem.dylib' : 'libc.so.6',
);
final _OpenCacheFileDart _openCacheFileNative = _cachePosixLibrary
    .lookupFunction<_OpenCacheFileNative, _OpenCacheFileDart>('open');
final _FchmodCacheFileDart _fchmodCacheFileNative = _cachePosixLibrary
    .lookupFunction<_FchmodCacheFileNative, _FchmodCacheFileDart>('fchmod');
final _CloseCacheFileDart _closeCacheFileNative = _cachePosixLibrary
    .lookupFunction<_CloseCacheFileNative, _CloseCacheFileDart>('close');
final _ErrnoLocationDart _cacheErrnoLocation = _cachePosixLibrary
    .lookupFunction<_ErrnoLocationNative, _ErrnoLocationDart>(
      Platform.isMacOS ? '__error' : '__errno_location',
    );

int _openCacheFileWithFfi(String path, int flags, int mode) {
  final nativePath = path.toNativeUtf8();
  try {
    final descriptor = _openCacheFileNative(nativePath, flags, mode);
    // Capture errno before freeing nativePath can make another libc call.
    _lastOpenCacheFileError =
        descriptor < 0 ? _cacheErrnoFromPosix() : null;
    return descriptor;
  } finally {
    malloc.free(nativePath);
  }
}

int _cacheErrnoFromPosix() => _cacheErrnoLocation().value;

int? _lastOpenCacheFileError;

// Use Dart tear-offs so the native bindings are resolved in the worker.
int _fchmodCacheFile(int descriptor, int mode) =>
    _fchmodCacheFileNative(descriptor, mode);
int _closeCacheFile(int descriptor) => _closeCacheFileNative(descriptor);

@visibleForTesting
CacheFileSyscallOverrides cacheFileSyscallOverridesForTesting =
    const CacheFileSyscallOverrides(
      open: _openCacheFileWithFfi,
      fchmod: _fchmodCacheFile,
      close: _closeCacheFile,
      errno: _cacheErrnoFromPosix,
    );

const _linuxExclusiveCreateFlags = 0xC1; // O_WRONLY | O_CREAT | O_EXCL
const _macosExclusiveCreateFlags = 0xA01; // O_WRONLY | O_CREAT | O_EXCL
const _posixEexist = 17;

/// Creates [path] exclusively with mode 0600 on Linux and macOS.
///
/// Returns false if another entry already occupies [path].
Future<bool> createCacheFileOwnerOnly(String path) async {
  if (!cachePermissionsApply) {
    throw UnsupportedError('Owner-only file creation requires Linux or macOS');
  }
  final calls = cacheFileSyscallOverridesForTesting;
  final (openError, fchmodError, closeError) = await Isolate.run(
    () => _createOwnerOnlyFile(path, calls),
  );
  if (openError != null) {
    if (openError == _posixEexist) return false;
    throw CacheFileCreationException(
      path: path,
      operation: 'open',
      errorCode: openError,
    );
  }

  if (fchmodError != null || closeError != null) {
    await _deleteNewOwnerOnlyFile(File(path));
    if (fchmodError != null) {
      if (closeError != null) {
        logCacheFailure(
          'owner-only cache file close failed during fchmod cleanup at '
          '${redactDiagnostic(path)} (errno $closeError)',
          error: _CacheFileSyscallFailure('close', closeError),
          stackTrace: StackTrace.current,
        );
      }
      throw CacheFileCreationException(
        path: path,
        operation: 'fchmod',
        errorCode: fchmodError,
      );
    }
    throw CacheFileCreationException(
      path: path,
      operation: 'close',
      errorCode: closeError!,
    );
  }
  return true;
}

// Keep the descriptor and errno reads in one synchronous worker operation.
// Only error codes cross isolates so cleanup and redaction use caller state.
(int?, int?, int?) _createOwnerOnlyFile(
  String path,
  CacheFileSyscallOverrides calls,
) {
  _lastOpenCacheFileError = null;
  final descriptor = calls.open(
    path,
    Platform.isMacOS ? _macosExclusiveCreateFlags : _linuxExclusiveCreateFlags,
    _ownerFileMode,
  );
  if (descriptor < 0) {
    return (_lastOpenCacheFileError ?? calls.errno(), null, null);
  }
  final fchmodError = calls.fchmod(descriptor, _ownerFileMode) == 0
      ? null
      : calls.errno();
  final closeError = calls.close(descriptor) == 0 ? null : calls.errno();
  return (null, fchmodError, closeError);
}

class _CacheFileSyscallFailure implements Exception {
  const _CacheFileSyscallFailure(this.operation, this.errorCode);

  final String operation;
  final int errorCode;

  @override
  String toString() => 'POSIX $operation failed (errno $errorCode)';
}

Future<void> _deleteNewOwnerOnlyFile(File file) async {
  try {
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return;
    if (type != FileSystemEntityType.file) {
      logCacheFailure(
        'new owner-only cache file cleanup skipped because the entry changed '
        'type at ${redactDiagnostic(file.path)}',
      );
      return;
    }
    if (await file.length() != 0) {
      logCacheFailure(
        'new owner-only cache file cleanup skipped because it is non-empty at '
        '${redactDiagnostic(file.path)}',
      );
      return;
    }
    await file.delete();
  } catch (error, stackTrace) {
    logCacheFailure(
      'new cache file not removed after owner-only creation failed at '
      '${redactDiagnostic(file.path)}',
      error: error,
      stackTrace: stackTrace,
    );
  }
}

/// Sets [path] to 0700 when it is an existing directory.
Future<void> restrictCacheDirectory(String path) =>
    _restrict(path, FileSystemEntityType.directory, _ownerDirectoryMode);

/// Sets [path] to 0600 when it is an existing file. A missing path is a no-op.
Future<void> restrictCacheFile(String path) =>
    _restrict(path, FileSystemEntityType.file, _ownerFileMode);

/// Writes [contents] to [file] owner-only. The bytes go to a temporary sibling
/// first, which is renamed over [file] only once it is restricted and checked.
/// The sibling is created empty at 0600 before any byte is written, so no
/// populated file ever exists at the default mode, even when writing or
/// cleanup fails. A file that disappears during restriction is not recreated
/// at the default mode.
Future<void> writeCacheFile(File file, String contents) =>
    writeCacheBytes(file, utf8.encode(contents));

String? _accountHashForCacheWrite(File file) {
  final parent = p.basename(p.dirname(file.path));
  final accountBucket = RegExp(r'^account-([0-9a-f]{64})$').firstMatch(parent);
  if (accountBucket != null) return accountBucket.group(1);
  if (parent != _envelopeBoardRoot) return null;

  final name = p.basename(file.path);
  if (!name.endsWith('.json')) return null;
  final String key;
  try {
    key = utf8.decode(
      base64Url.decode(name.substring(0, name.length - '.json'.length)),
    );
  } on FormatException {
    return null;
  }
  final accountId = _legacyBoardAccountIdForKey(key);
  if (accountId == null) return null;
  return sha256.convert(utf8.encode(accountId)).toString();
}

String? _legacyBoardAccountIdForKey(String key) {
  final hash = key.indexOf('#');
  if (hash < 0) return null;
  for (final marker in const ['-projects', '-project-', '-board-']) {
    final separator = key.indexOf(marker, hash + 1);
    if (separator <= hash + 1) continue;
    if (marker == '-projects' && separator + marker.length != key.length) {
      continue;
    }
    return key.substring(0, separator);
  }
  final separator = key.indexOf('-', hash + 1);
  if (separator <= hash + 1) return null;
  return key.substring(0, separator);
}

String _accountScopedTemporaryName(File file, String suffix) {
  final accountHash = _accountHashForCacheWrite(file);
  return accountHash == null
      ? '.cache-write$suffix'
      : '.account-$accountHash$suffix';
}

// Copies of abandoned writes must keep a single account-scoped suffix.
// Archived JSON indexes share the active index's temporary prefix.
String _cacheWritePrefix(String name) {
  if (_legacyImageIndex.hasMatch(name)) {
    final sibling = name.indexOf('.json.');
    if (sibling >= 0) return name.substring(0, sibling + '.json'.length);
  } else if (!_legacyBoardWriteTemporary.hasMatch(name) &&
      !_boundedBoardWriteTemporary.hasMatch(name)) {
    return name;
  }
  return name.replaceFirst(_trailingTemporarySuffixes, '');
}

/// Writes [contents] to [file] owner-only, preserving arbitrary cache bytes.
Future<void> writeCacheBytes(File file, List<int> contents) async {
  if (!cachePermissionsApply) {
    await file.writeAsBytes(contents);
    return;
  }
  final timestamp = DateTime.now().microsecondsSinceEpoch;
  final random = Random().nextInt(1 << 31);
  final suffix = '.$timestamp.$random.tmp';
  final prefix = _cacheWritePrefix(p.basename(file.path));
  final temporaryName = '$prefix$suffix';
  final boundedTemporaryName =
      utf8.encode(temporaryName).length <= _maxCacheFilenameBytes
      ? temporaryName
      : _accountScopedTemporaryName(
          File(p.join(file.parent.path, prefix)),
          suffix,
        );
  final temporary = File(p.join(p.dirname(file.path), boundedTemporaryName));
  var temporaryCreated = false;
  try {
    temporaryCreated = await createCacheFileOwnerOnly(temporary.path);
    if (!temporaryCreated) {
      throw FileSystemException(
        'Cache temporary file already exists',
        temporary.path,
      );
    }
    final handle = await temporary.open(mode: FileMode.writeOnly);
    try {
      await restrictCacheFile(temporary.path);
      final mode = (await FileStat.stat(temporary.path)).mode & _permissionBits;
      if (mode != _ownerFileMode) {
        throw CachePermissionFailure(
          'Cache file ${redactDiagnostic(file.path)} was not restricted',
          cause: RedactedCacheCause(
            StateError('The cache file mode did not match the owner-only mode'),
            StackTrace.current,
          ),
        );
      }
      await handle.writeFrom(contents);
    } finally {
      await handle.close();
    }
    await temporary.rename(file.path);
  } catch (_) {
    try {
      if (temporaryCreated && await temporary.exists()) {
        await temporaryFileDelete(temporary);
      }
    } catch (error, stackTrace) {
      // The original failure is the one the caller needs. A temporary file that
      // cannot be removed is logged here instead of replacing it.
      logCacheFailure(
        'cache temporary file not removed',
        error: error,
        stackTrace: stackTrace,
      );
    }
    rethrow;
  }
}

/// Removes a temporary sibling left by a failed [writeCacheFile]. Tests replace
/// it to make the removal fail.
Future<void> Function(File file) temporaryFileDelete = (file) async {
  await file.delete();
};

/// Restricts [root] and every directory and file beneath it. Symbolic links
/// are skipped entirely: chmod follows links, so a link must never be used to
/// change the mode of a file outside the cache.
Future<void> restrictCacheTree(String root) async {
  if (!cachePermissionsApply) return;
  if (await FileSystemEntity.type(root, followLinks: false) ==
      FileSystemEntityType.notFound) {
    return;
  }
  await cacheTreeSweepObserver(root);
  await restrictCacheDirectory(root);
  final directories = <String>[];
  final files = <String>[];
  await for (final entry in Directory(
    root,
  ).list(recursive: true, followLinks: false)) {
    if (entry is Directory) {
      directories.add(entry.path);
    } else if (entry is File) {
      files.add(entry.path);
    }
  }
  await _restrictAll(
    directories,
    FileSystemEntityType.directory,
    _ownerDirectoryMode,
  );
  await _restrictAll(files, FileSystemEntityType.file, _ownerFileMode);
}

/// Paths per chmod process. Keeps each command line well under the argument
/// limit while still avoiding one process per legacy file.
const _chmodBatchSize = 256;

/// Restricts many entries of one [expected] type. Each entry is type-checked
/// and mode-checked first, then the ones that need a change share one chmod
/// process per batch.
Future<void> _restrictAll(
  List<String> paths,
  FileSystemEntityType expected,
  int mode,
) async {
  final stale = <String>[];
  for (final path in paths) {
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) continue;
    if (type != expected) {
      throw _unexpectedType(path, expected);
    }
    if ((await FileStat.stat(path)).mode & _permissionBits != mode) {
      stale.add(path);
    }
  }
  for (var i = 0; i < stale.length; i += _chmodBatchSize) {
    final end = min(i + _chmodBatchSize, stale.length);
    await _chmod(stale.sublist(i, end), expected, mode);
  }
}

/// Receives each path before its mode is checked. Tests count these to see how
/// often a cache's permissions are checked.
void Function(String path) permissionCheckObserver = (_) {};

/// Receives each root whose full legacy tree walk begins.
@visibleForTesting
FutureOr<void> Function(String path) cacheTreeSweepObserver = (_) {};

Future<void> _restrict(
  String path,
  FileSystemEntityType expected,
  int mode,
) async {
  if (!cachePermissionsApply) return;
  permissionCheckObserver(path);
  final type = await FileSystemEntity.type(path, followLinks: false);
  if (type == FileSystemEntityType.notFound) return;
  if (type != expected) {
    throw _unexpectedType(path, expected);
  }
  if ((await FileStat.stat(path)).mode & _permissionBits == mode) return;
  await _chmod([path], expected, mode);
}

/// Runs chmod. Tests replace it to remove a path between the stat and the
/// change, the race that [_chmod] must tolerate.
Future<ProcessResult> Function(String executable, List<String> arguments)
chmodProcess = _runCachePermissionProcess;

Future<ProcessResult> _runCachePermissionProcess(
  String executable,
  List<String> arguments,
) async {
  final result = await Isolate.run(() async {
    final result = await Process.run(executable, arguments);
    return (result.pid, result.exitCode, result.stdout, result.stderr);
  });
  return ProcessResult(result.$1, result.$2, result.$3, result.$4);
}

/// Runs ownership checks during legacy-cache migration. Tests replace it to
/// simulate a failed `id` or `stat` command.
Future<ProcessResult> Function(String executable, List<String> arguments)
cacheOwnershipProcess = Process.run;

/// Reads Linux account and directory group metadata while validating cache paths.
@visibleForTesting
Future<ProcessResult> Function(String executable, List<String> arguments)
cachePrimaryGroupProcess = _runCachePermissionProcess;

/// Reads NSS source configuration while validating group-writable cache paths.
@visibleForTesting
Future<String> Function() cacheNsswitchConfiguration =
    () => File('/etc/nsswitch.conf').readAsString();

/// chmod fails the whole call when one path disappears after it was checked,
/// although it still changes the others. A path that is gone, or already has
/// [mode], counts as restricted. Anything else is a real failure.
Future<void> _chmod(
  List<String> paths,
  FileSystemEntityType expected,
  int mode,
) async {
  final result = await chmodProcess('chmod', [mode.toRadixString(8), ...paths]);
  if (result.exitCode == 0) return;
  for (final path in paths) {
    if (!await _isRestricted(path, expected, mode)) {
      final failure = ProcessException(
        'chmod',
        [mode.toRadixString(8), ...paths],
        result.stderr as String,
        result.exitCode,
      );
      throw CachePermissionFailure(
        'Cache permissions could not be restricted: '
        '${redactDiagnostic(path)} to ${mode.toRadixString(8)}: '
        '${redactDiagnostic(result.stderr)}',
        cause: RedactedCacheCause(failure, StackTrace.current),
      );
    }
  }
}

CachePermissionException _unexpectedType(
  String path,
  FileSystemEntityType expected,
) => CachePermissionFailure(
  'Cache entry ${redactDiagnostic(path)} is not a '
  '${expected == FileSystemEntityType.directory ? 'directory' : 'file'}',
  cause: RedactedCacheCause(
    StateError('Cache entry has an unexpected filesystem type'),
    StackTrace.current,
  ),
);

Future<bool> _isRestricted(
  String path,
  FileSystemEntityType expected,
  int mode,
) async {
  final type = await FileSystemEntity.type(path, followLinks: false);
  if (type == FileSystemEntityType.notFound) return true;
  if (type != expected) return false;
  return (await FileStat.stat(path)).mode & _permissionBits == mode;
}

/// Restricts a metadata index at [index] and the sidecar files SQLite creates
/// beside it. A missing file is a no-op.
Future<void> restrictCacheIndex(String index) async {
  for (final suffix in const ['', '-journal', '-wal', '-shm']) {
    await restrictCacheFile('$index$suffix');
  }
}
