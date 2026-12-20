import 'security_redaction.dart';

/// A cause that retains its error type, redacted message, and redacted stack.
class RedactedCacheCause {
  RedactedCacheCause(Object error, StackTrace stackTrace)
    : errorType = redactDiagnostic(error.runtimeType),
      message = redactDiagnostic(error),
      stackTrace = StackTrace.fromString(redactDiagnostic(stackTrace));

  final String errorType;
  final String message;
  final StackTrace stackTrace;

  @override
  String toString() => '$errorType: $message';
}

enum CacheOperation {
  cache,
  getSingleFile,
  getFile,
  getFileStream,
  downloadFile,
  getFileFromCache,
  getFileFromMemory,
  putFile,
  putFileStream,
  removeFile,
  emptyCache,
  openCacheInfo,
  dispose,
  fileService,
}

enum CacheName { account, envelopes, legacy, media }

/// A cache purge did not remove every target entry.
///
/// The cause is retained only as a redacted summary. Keeping the original
/// exception here would let a filesystem or transport error retain a token
/// after the purge crossed a security boundary.
class CachePurgeException implements Exception {
  CachePurgeException._(this.cacheName, this.cause);

  factory CachePurgeException.withCause(
    CacheName cacheName,
    Object error,
    StackTrace stackTrace,
  ) {
    final cause = switch (error) {
      RedactedCacheCause() => error,
      CacheOperationException(:final cause) => cause,
      CachePurgeException(:final cause) => cause,
      _ => RedactedCacheCause(error, stackTrace),
    };
    return CachePurgeException._(cacheName, cause);
  }

  final CacheName cacheName;
  final RedactedCacheCause cause;

  @override
  String toString() => 'CachePurgeException(${cacheName.name}): $cause';
}

/// A cache backend failed. The cause and its stack are kept only after
/// redaction, because the backend exception may contain a URL, header, or
/// credential. The redacted cause is logged where the failure is raised.
class CacheOperationException implements Exception {
  CacheOperationException._(this.operation, this.cause, this._detail);

  factory CacheOperationException.withCause(
    CacheOperation operation,
    Object error,
    StackTrace stackTrace, {
    String? detail,
  }) {
    final cause = switch (error) {
      RedactedCacheCause() => error,
      CacheOperationException(:final cause) => cause,
      CachePurgeException(:final cause) => cause,
      _ => RedactedCacheCause(error, stackTrace),
    };
    final diagnostic = error is CacheOperationException
        ? error._detail
        : detail;
    return CacheOperationException._(
      operation,
      cause,
      diagnostic == null ? null : redactDiagnostic(diagnostic),
    );
  }

  final CacheOperation operation;
  final RedactedCacheCause cause;
  final String? _detail;

  @override
  String toString() {
    final name = 'CacheOperationException(${operation.name})';
    return _detail == null ? name : '$name: $_detail';
  }
}
