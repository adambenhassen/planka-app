import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:planka_app/api/planka_api.dart';
import 'package:planka_app/attachment_copies.dart';

void main() {
  late Directory support;

  setUp(() {
    support = Directory.systemTemp.createTempSync('planka-attachment-copies');
  });

  tearDown(() {
    if (support.existsSync()) support.deleteSync(recursive: true);
  });

  AttachmentCopies copies() =>
      AttachmentCopies(supportDirectory: () async => support);

  int mode(String path) => FileStat.statSync(path).mode & 0x1ff;

  test(
    'a copy is 600 inside a 700 directory owned by the user',
    () async {
      final path = await copies().prepare('a1', 'report.pdf');
      final root = p.dirname(path);

      expect(p.isWithin(support.path, path), isTrue);
      expect(mode(root), 0x1c0); // 0o700
      expect(mode(path), 0x180); // 0o600
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test(
    'a downloaded copy keeps 600 and holds the server bytes',
    () async {
      final server = await HttpServer.bind('127.0.0.1', 0);
      server.listen((request) async {
        request.response.write('pdf-bytes');
        await request.response.close();
      });
      try {
        final api = PlankaApi('http://127.0.0.1:${server.port}', 'jwt');
        final path = await copies().prepare('a1', 'report.pdf');
        await api.download('/attachments/a1/download/report.pdf', path);

        expect(File(path).readAsStringSync(), 'pdf-bytes');
        expect(mode(path), 0x180); // 0o600
      } finally {
        await server.close(force: true);
      }
    },
    skip: Platform.isWindows ? 'POSIX modes do not apply on Windows' : false,
  );

  test('a name with path separators stays inside the copy directory', () async {
    final path = await copies().prepare('a1', '../../escape/../x.pdf');

    expect(p.dirname(path), p.dirname(await copies().prepare('a2', 'y')));
    expect(p.isWithin(support.path, path), isTrue);
  });

  test('purge at the next launch deletes copies from earlier runs', () async {
    final earlier = await copies().prepare('a1', 'report.pdf');
    File(earlier).writeAsStringSync('pdf');

    await copies().purgeStale();

    expect(File(earlier).existsSync(), isFalse);
    expect(Directory(p.dirname(earlier)).existsSync(), isFalse);
  });

  test('purge with no copies yet does nothing', () async {
    await copies().purgeStale();

    expect(support.existsSync(), isTrue);
  });
}
