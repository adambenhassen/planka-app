import 'package:flutter_test/flutter_test.dart';
import 'package:planka_app/cache_purge.dart';

void main() {
  test('a backend failure keeps only its redacted cause and stack', () {
    final error = CacheOperationException(
      'getSingleFile',
      'request failed token=s3cretvalue',
      StackTrace.current,
    );

    expect(error.cause, contains('[REDACTED]'));
    expect(error.cause, isNot(contains('s3cretvalue')));
    expect(error.causeStackTrace.toString(), isNotEmpty);
    expect(error.toString(), 'CacheOperationException(getSingleFile)');
  });
}
