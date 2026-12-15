import 'package:flutter_test/flutter_test.dart';
import 'package:planka_app/cache_purge.dart';

void main() {
  test('a backend failure keeps only its redacted cause and stack', () {
    final error = CacheOperationException.withCause(
      CacheOperation.getSingleFile,
      'request failed token=s3cretvalue',
      StackTrace.current,
    );

    expect(error.operation, CacheOperation.getSingleFile);
    expect(error.cause.errorType, 'String');
    expect(error.cause.message, contains('[REDACTED]'));
    expect(error.cause.message, isNot(contains('s3cretvalue')));
    expect(error.cause.stackTrace.toString(), isNotEmpty);
    expect(error.toString(), 'CacheOperationException(getSingleFile)');
  });

  test('a purge preserves a cache operation cause', () {
    final cause = CacheOperationException.withCause(
      CacheOperation.openCacheInfo,
      StateError('index could not be restricted'),
      StackTrace.current,
    );

    final error = CachePurgeException.withCause(
      'media',
      cause,
      StackTrace.current,
    );

    expect(error.cause, same(cause.cause));
    expect(error.cause.message, contains('index could not be restricted'));
    expect(error.cause.errorType, 'StateError');
    expect(error.cause.stackTrace.toString(), isNotEmpty);
  });

  test('wrapping a cache operation keeps the original error type', () {
    final inner = CacheOperationException.withCause(
      CacheOperation.cache,
      StateError('metadata failed'),
      StackTrace.current,
    );

    final outer = CacheOperationException.withCause(
      CacheOperation.putFile,
      inner,
      StackTrace.current,
    );

    expect(outer.cause, same(inner.cause));
    expect(outer.cause.errorType, 'StateError');
    expect(outer.cause.message, contains('metadata failed'));
  });
}
