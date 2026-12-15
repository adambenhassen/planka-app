import 'package:flutter_test/flutter_test.dart';
import 'package:planka_app/cache_purge.dart';

void main() {
  test('a backend failure keeps only its redacted cause and stack', () {
    final error = CacheOperationException.withCause(
      'getSingleFile',
      'request failed token=s3cretvalue',
      StackTrace.current,
    );

    expect(error.cause?.errorType, 'String');
    expect(error.cause?.message, contains('[REDACTED]'));
    expect(error.cause?.message, isNot(contains('s3cretvalue')));
    expect(error.cause?.stackTrace.toString(), isNotEmpty);
    expect(error.toString(), 'CacheOperationException(getSingleFile)');
  });

  test('a purge preserves a cache operation cause', () {
    final cause = CacheOperationException.withCause(
      'openCacheInfo',
      StateError('index could not be restricted'),
      StackTrace.current,
    );

    final error = CachePurgeException('media', cause, StackTrace.current);

    expect(error.cause, contains('index could not be restricted'));
    expect(error.cause, contains('StateError'));
    expect(error.causeStackTrace.toString(), isNotEmpty);
  });

  test('wrapping a cache operation keeps the original error type', () {
    final inner = CacheOperationException.withCause(
      'cache',
      StateError('metadata failed'),
      StackTrace.current,
    );

    final outer = CacheOperationException.withCause(
      'putFile',
      inner,
      StackTrace.current,
    );

    expect(outer.cause?.errorType, 'StateError');
    expect(outer.cause?.message, contains('metadata failed'));
  });
}
