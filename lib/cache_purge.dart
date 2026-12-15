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

/// A cache purge did not remove every target entry.
///
/// The cause is retained only as a redacted summary. Keeping the original
/// exception here would let a filesystem or transport error retain a token
/// after the purge crossed a security boundary.
class CachePurgeException implements Exception {
  CachePurgeException(
    String cacheName,
    Object cause,
    StackTrace causeStackTrace,
  ) : cacheName = _safeName(cacheName),
      cause = redactDiagnostic(_purgeCause(cause)),
      causeStackTrace = StackTrace.fromString(
        redactDiagnostic(_purgeCauseStack(cause, causeStackTrace)),
      );

  final String cacheName;
  final String cause;
  final StackTrace causeStackTrace;

  @override
  String toString() => 'CachePurgeException($cacheName)';

  static Object _purgeCause(Object cause) =>
      cause is CacheOperationException && cause.cause != null
      ? cause.cause!
      : cause;

  static StackTrace _purgeCauseStack(Object cause, StackTrace stackTrace) =>
      cause is CacheOperationException && cause.cause != null
      ? cause.cause!.stackTrace
      : stackTrace;

  static String _safeName(String value) => switch (value) {
    'account' || 'envelopes' || 'legacy' || 'media' => value,
    _ => 'cache',
  };
}

/// A cache backend failed. The cause and its stack are kept only after
/// redaction, because the backend exception may contain a URL, header, or
/// credential. The redacted cause is logged where the failure is raised.
class CacheOperationException implements Exception {
  CacheOperationException(String operation, {this.cause})
    : operation = switch (operation) {
         'getSingleFile' ||
         'getFile' ||
         'getFileStream' ||
         'downloadFile' ||
         'getFileFromCache' ||
         'getFileFromMemory' ||
         'putFile' ||
         'putFileStream' ||
         'removeFile' ||
         'emptyCache' ||
         'openCacheInfo' ||
         'dispose' ||
         'fileService' => operation,
         _ => 'cache',
       };

  factory CacheOperationException.withCause(
    String operation,
    Object error,
    StackTrace stackTrace,
  ) {
    final cause = error is CacheOperationException && error.cause != null
        ? error.cause!
        : RedactedCacheCause(error, stackTrace);
    return CacheOperationException(operation, cause: cause);
  }

  final String operation;
  final RedactedCacheCause? cause;

  @override
  String toString() => 'CacheOperationException($operation)';
}
